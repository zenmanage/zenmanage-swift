import Foundation

/// Where the rules come from: the API, or a stand-in for it in tests.
protocol RulesSource: AnyObject {
    func getRules() async throws -> (envelope: RulesEnvelope, payload: Data)
}

extension APIClient: RulesSource {}

/// Holds the rules for a flag manager and all its copies, and loads them when they are due.
///
/// - One load runs at a time, in a task of its own. It belongs to no caller, so one that is cancelled only stops
///   waiting. The load goes on, even with nobody left, because the next call needs the rules too.
/// - Without rules, evaluations wait for the load in progress. With rules, only the evaluation that starts a reload
///   waits for it. The others use the old rules.
/// - After a failed load, evaluations use the old rules, or the defaults, and don't ask again until a wait is over.
/// - A refresh always asks the API after it was called, so it waits for the load in progress to end. Refreshes that
///   wait at the same time share the next load.
///
/// The lock is only held to read or replace `state` and `lastLoad`: never during a call to the cache, the logger or the
/// API.
final class RuleStore: @unchecked Sendable {
    /// Older releases have keys of their own, because an app that goes back to one must not get what this release saves.
    /// 2.1.0 and 2.1.1 (`zenmanage_rules_v2`) use an entry however old it is, and never load the rules again. Those
    /// before them (`zenmanage_rules`) compare hashes of identifiers with raw ones. This release doesn't read their keys
    /// either, so the first load after an upgrade asks the API.
    static let cacheKey = "zenmanage_rules_v3"

    /// How long no evaluation asks for the rules after a load failed, or the TTL if that is shorter. Also how far the
    /// clocks of two processes that share a cache can be apart.
    static let longestWait: TimeInterval = 30

    /// How long past the TTL the cache keeps the rules, for an app that restarts while the API can't be reached.
    static let keepExpired: TimeInterval = 30 * 24 * 60 * 60

    /// The longest time a cache is asked to keep an entry: 68 years. A cache can turn it into an `Int`, which has 32 bits
    /// on some watches, or into a date.
    static let longestCacheTTL = TimeInterval(Int32.max)

    private let source: any RulesSource
    private let cache: any RuleCache
    private let logger: any ZenmanageLogger
    private let clock: RulesClock
    private let cacheTimeout: TimeInterval

    /// 0 when the rules in memory never expire by themselves.
    private let cacheTTL: TimeInterval
    /// How long loaded rules are good for.
    private let lifetime: TimeInterval
    private let failedLoadWait: TimeInterval

    /// Calls to the cache are made here. They can block, and the threads that Swift runs tasks on are few.
    private let cacheQueue = DispatchQueue(label: "com.zenmanage.rules-cache", qos: .userInitiated)

    private let lock = NSLock()
    // Only the load in progress replaces the state.
    private var state = RulesState.initial
    private var lastLoad: Load?
    private var isLoading = false
    private var isCacheBusy = false

    /// - Parameter cacheTimeout: How long a load waits for one call to the cache. Without a limit, a cache that never
    ///   answers would keep the rules from ever being loaded again.
    init(
        source: any RulesSource,
        cache: any RuleCache,
        cacheTTL: TimeInterval,
        logger: any ZenmanageLogger,
        clock: RulesClock = .system,
        cacheTimeout: TimeInterval = 10
    ) {
        self.source = source
        self.cache = cache
        self.logger = logger
        self.clock = clock
        self.cacheTimeout = cacheTimeout
        // Also 0 when it isn't a number.
        self.cacheTTL = cacheTTL > 0 ? cacheTTL : 0
        lifetime = cacheTTL > 0 ? cacheTTL : .infinity
        failedLoadWait = min(lifetime, Self.longestWait)
    }

    // MARK: For callers

    /// The rules to evaluate with, loaded first when they are due.
    ///
    /// - Returns: The state, and whether it has no rules because the calling task was cancelled.
    func current() async -> (state: RulesState, isCancelled: Bool) {
        let now = clock.now()
        let state = currentState()

        return state.isDue(at: now) ? await loadIfDue() : (state, false)
    }

    /// Loads the rules from the API, with a request made after this was called.
    ///
    /// - Throws: The load error, and the old rules then stay. `CancellationError` if the calling task was cancelled.
    func refresh() async throws {
        let lastWhenCalled = locked { lastLoad?.number ?? 0 }

        while true {
            try Task.checkCancellation()

            switch nextStepOfRefresh(after: lastWhenCalled) {
            case .refuse:
                throw ZenmanageError.fetchRules(
                    "refreshRules() can't be called by the cache or the logger while the rules are being loaded"
                )
            case let .wait(load):
                guard await load.ended.wait() else {
                    throw CancellationError()
                }
            case let .run(load):
                start(load)
                guard await load.ended.wait() else {
                    throw CancellationError()
                }
                return try Self.throwError(of: load)
            case let .done(load):
                return try Self.throwError(of: load)
            }
        }
    }

    private enum EvaluationStep {
        case serve(RulesState)
        case wait(Load)
        case run(Load)
    }

    private enum RefreshStep {
        case refuse
        case wait(Load)
        case run(Load)
        case done(Load)
    }

    private func loadIfDue() async -> (state: RulesState, isCancelled: Bool) {
        // A cancelled task gets what there is, and starts no load.
        guard !Task.isCancelled else {
            return stateForCancelled()
        }

        switch nextStepOfEvaluation() {
        case let .serve(state):
            return (state, false)
        case let .wait(load):
            guard await load.settled.wait() else {
                return stateForCancelled()
            }
        case let .run(load):
            start(load)
            // Until the rules are saved, not just loaded: a program that evaluates one flag and exits would never save
            // them otherwise.
            guard await load.ended.wait() else {
                return stateForCancelled()
            }
        }

        return (currentState(), false)
    }

    private func nextStepOfEvaluation() -> EvaluationStep {
        let now = clock.now()
        let ownLoad = Load.current

        return locked {
            guard state.isDue(at: now) else {
                return .serve(state)
            }

            guard isLoading, let load = lastLoad else {
                return .run(newLoad(isRefresh: false))
            }

            // The cache or the logger can evaluate a flag during a load. It gets what there is, since the load may not go
            // on until it has returned.
            return state.rules != nil || load.settled.isSet || load === ownLoad ? .serve(state) : .wait(load)
        }
    }

    private func nextStepOfRefresh(after lastWhenCalled: Int) -> RefreshStep {
        let ownLoad = Load.current

        return locked {
            if let load = lastLoad {
                if isLoading {
                    return load === ownLoad ? .refuse : .wait(load)
                }

                if load.number > lastWhenCalled, load.answersRefresh {
                    return .done(load)
                }
            }

            return .run(newLoad(isRefresh: true))
        }
    }

    private func stateForCancelled() -> (state: RulesState, isCancelled: Bool) {
        let state = currentState()
        return (state, state.rules == nil)
    }

    private static func throwError(of load: Load) throws {
        if let error = load.error {
            throw error
        }
    }

    // MARK: State

    /// Not for asynchronous work, so the lock is never held during it.
    private func locked<Value>(_ body: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func currentState() -> RulesState {
        locked { state }
    }

    /// The load in progress, or the last one.
    var latestLoad: Load? {
        locked { lastLoad }
    }

    /// Call it with the lock, when no load is in progress.
    private func newLoad(isRefresh: Bool) -> Load {
        let load = Load(number: (lastLoad?.number ?? 0) + 1, isRefresh: isRefresh)
        lastLoad = load
        isLoading = true
        return load
    }

    // MARK: One load

    /// Detached, so the load has nothing of its caller: no actor, no task-local values, and no cancellation. The priority
    /// is fixed because callers of any priority can wait for it, and waiting doesn't raise it.
    private func start(_ load: Load) {
        Task.detached(priority: .userInitiated) { [self] in
            await Load.$current.withValue(load) {
                await run(load)
            }
        }
    }

    private func run(_ load: Load) async {
        if load.isRefresh {
            logger.info("Refreshing rules from API", metadata: nil)
        }

        let mustAskAPI = load.isRefresh || currentState().mustAskAPI
        let hasSavedRules = mustAskAPI ? false : await useSavedRules(load)
        if !hasSavedRules {
            await askAPI(load)
        }

        locked { isLoading = false }
        load.settled.set()
        load.ended.set()
    }

    /// Uses the rules in the cache, if they are newer than those in memory and still good. False if the API must be asked.
    private func useSavedRules(_ load: Load) async -> Bool {
        guard
            let saved = await readCache(load),
            isNewer(saved, than: currentState().rules),
            timeLeft(saved.askedAt) > 0,
            let rules = decode(saved, load)
        else {
            return false
        }

        logger.debug("Loaded rules from cache", metadata: ["flag_count": "\(rules.envelope.flags.count)"])
        settle(load, rules, goodFor: timeLeft(saved.askedAt))
        return true
    }

    private func askAPI(_ load: Load) async {
        logger.info("Fetching rules from API", metadata: nil)
        // In whole milliseconds, which is what the cache entry gets.
        let askedAt = (clock.now().wall * 1000).rounded() / 1000

        do {
            let (envelope, payload) = try await source.getRules()
            let oldRules = currentState().rules
            let rules = LoadedRules(envelope: envelope, askedAt: askedAt)

            settle(load, rules, goodFor: lifetime)
            load.isFromAPI = true
            logUnmatchableIdentifiers(in: envelope)
            await save(load, payload, askedAt: askedAt, replacing: oldRules)
        } catch {
            await fail(load, error)
        }
    }

    /// Starts the wait after a load that failed, and logs it.
    ///
    /// The old rules can be the ones in the cache, even if they are past the TTL: when an app starts in an outage, or
    /// when another process saved newer ones than this one has. When a refresh failed, an app that has rules keeps those.
    private func fail(_ load: Load, _ error: Error) async {
        load.error = error

        let old = currentState()
        let mustAskAPI = old.mustAskAPI || load.isRefresh
        var rules = old.rules

        if rules == nil || !mustAskAPI,
           let saved = await readCache(load),
           isNewer(saved, than: rules),
           let savedRules = decode(saved, load)
        {
            rules = savedRules
        }

        settle(load, rules, goodFor: failedLoadWait, error: error, mustAskAPI: mustAskAPI)
        logger.warn(
            rules == nil
                ? "Failed to load rules, falling back to configured defaults"
                : "Failed to load rules, keeping the old rules",
            metadata: ["error": error.localizedDescription]
        )
    }

    /// Replaces the state, and releases the evaluations that wait for it.
    private func settle(
        _ load: Load,
        _ rules: LoadedRules?,
        goodFor: TimeInterval,
        error: Error? = nil,
        mustAskAPI: Bool = false
    ) {
        let next = RulesState(rules: rules, since: clock.now(), goodFor: goodFor, error: error, mustAskAPI: mustAskAPI)
        locked { state = next }
        load.settled.set()
    }

    private func logUnmatchableIdentifiers(in envelope: RulesEnvelope) {
        if envelope.identifierMatching == .unmatchable {
            logger.warn(
                "The rules hash identifiers in a way this SDK version cannot match, so no context or segment rule will match. Update the Zenmanage SDK.",
                metadata: nil
            )
        }
    }

    // MARK: Cache

    /// A cache entry, not decoded yet: that logs every flag this release can't read, so it is left until the rules are
    /// used.
    private struct SavedRules: Sendable {
        let file: String
        let askedAt: TimeInterval?
    }

    private func save(_ load: Load, _ payload: Data, askedAt: TimeInterval, replacing oldRules: LoadedRules?) async {
        // Another process can have asked later and saved its rules already. Those stay, and are used here too. The rules
        // this load replaces are not such rules, even if the clock was set back since.
        if let saved = await readCache(load),
           let savedAt = saved.askedAt, savedAt > askedAt, savedAt != oldRules?.askedAt,
           let rules = decode(saved, load)
        {
            settle(load, rules, goodFor: cacheTTL > 0 ? timeLeft(savedAt) : lifetime)
            return
        }

        do {
            let entry = try SavedTime.add(askedAt, to: payload)
            let ttl = min(cacheTTL + Self.keepExpired, Self.longestCacheTTL)
            try await callCache(load) { try $0.set(Self.cacheKey, value: entry, ttl: ttl) }
        } catch {
            reportCacheFailure(load, "Failed to save the rules to the cache", error)
        }
    }

    /// The entry in the cache, or nil when it has none that can be read.
    private func readCache(_ load: Load) async -> SavedRules? {
        guard !load.cacheFailed else {
            return nil
        }

        do {
            guard let file = try await callCache(load, { try $0.get(Self.cacheKey) }), !file.isEmpty else {
                return nil
            }

            return SavedRules(file: file, askedAt: try readTime(in: file))
        } catch {
            reportCacheFailure(load, "Failed to read the rules from the cache", error)
            return nil
        }
    }

    private func decode(_ saved: SavedRules, _ load: Load) -> LoadedRules? {
        let decoder = JSONDecoder()
        decoder.userInfo[.zenmanageLogger] = logger

        do {
            let envelope = try decoder.decode(RulesEnvelope.self, from: Data(saved.file.utf8))
            logUnmatchableIdentifiers(in: envelope)
            return LoadedRules(envelope: envelope, askedAt: saved.askedAt)
        } catch {
            reportCacheFailure(load, "Failed to read the rules from the cache", error)
            return nil
        }
    }

    /// When a cache entry says the API was asked, or nil when it doesn't say.
    ///
    /// A time that makes no sense counts as long ago. Two devices can differ by a little, but a time further ahead means
    /// that a clock was set back, and the rules could seem new for years.
    private func readTime(in file: String) throws -> TimeInterval? {
        guard let askedAt = try JSONDecoder().decode(SavedTime.self, from: Data(file.utf8)).askedAt else {
            return nil
        }

        return askedAt >= 0 && askedAt <= clock.now().wall + Self.longestWait ? askedAt : 0
    }

    private func isNewer(_ saved: SavedRules, than rules: LoadedRules?) -> Bool {
        rules?.isOlder(than: saved.askedAt) ?? true
    }

    /// What is left of the lifetime of rules from the cache.
    ///
    /// An entry that doesn't say how old it is counts as new: an app may have put it there. With a TTL of 0, one that
    /// does say has nothing left. It only serves an outage.
    private func timeLeft(_ askedAt: TimeInterval?) -> TimeInterval {
        guard let askedAt else {
            return lifetime
        }

        return cacheTTL - max(0, clock.now().wall - askedAt)
    }

    /// Calls the cache on a queue of its own, and waits no longer than `cacheTimeout`.
    ///
    /// A call that takes longer can't be stopped. Until it returns, the cache gets no other, so one that never answers
    /// holds up one thread and one load.
    private func callCache<Value: Sendable>(
        _ load: Load,
        _ call: @escaping @Sendable (any RuleCache) throws -> Value
    ) async throws -> Value {
        let isFree: Bool = locked {
            defer { isCacheBusy = true }
            return !isCacheBusy
        }
        guard isFree else {
            throw ZenmanageError.cache("The cache has not answered an earlier call yet")
        }

        return try await withCheckedThrowingContinuation { continuation in
            let first = FirstResult(continuation)
            let timeout = cacheTimeout

            cacheQueue.async { [self] in
                // A task that the cache starts here gets the load too.
                let result = Load.$current.withValue(load) { Result { try call(cache) } }
                locked { isCacheBusy = false }
                first.resume(with: result)
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                first.resume(with: .failure(ZenmanageError.cache("The cache took longer than \(Int(timeout)) seconds")))
            }
        }
    }

    /// Logs trouble with the cache, once for each load.
    private func reportCacheFailure(_ load: Load, _ message: String, _ error: Error) {
        guard !load.cacheFailed else {
            return
        }

        load.cacheFailed = true
        logger.warn(message, metadata: ["error": error.localizedDescription])
    }
}

/// The field of a cache entry with the time the API was asked for the rules, in Unix seconds.
struct SavedTime: Decodable {
    let askedAt: TimeInterval?

    enum CodingKeys: String, CodingKey {
        case askedAt = "zenmanage_asked_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        if try !container.contains(.askedAt) || container.decodeNil(forKey: .askedAt) {
            askedAt = nil
        } else {
            askedAt = (try? container.decode(TimeInterval.self, forKey: .askedAt)) ?? 0
        }
    }

    /// The rules file with the time as its first field. The rest stays as it arrived, so a later release can still read
    /// what this one skipped.
    static func add(_ askedAt: TimeInterval, to file: Data) throws -> String {
        guard var entry = String(data: file, encoding: .utf8), let start = entry.utf8.firstIndex(of: UInt8(ascii: "{")) else {
            throw ZenmanageError.cache("The rules are not UTF-8")
        }

        entry.insert(contentsOf: "\"\(CodingKeys.askedAt.rawValue)\":\(askedAt),", at: entry.utf8.index(after: start))
        return entry
    }
}
