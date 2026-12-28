import Foundation

/// One moment by two clocks, each in seconds.
struct Moment: Sendable {
    /// Only goes forward, whatever the date is set to.
    let monotonic: TimeInterval
    /// Unix time. It can be set, but another process can read the same one.
    let wall: TimeInterval
}

/// Where the time comes from, so that tests can set it.
struct RulesClock: Sendable {
    let now: @Sendable () -> Moment

    /// `CLOCK_MONOTONIC_RAW` goes on while the device sleeps, which `ProcessInfo.systemUptime` doesn't.
    static let system = RulesClock {
        Moment(
            monotonic: TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000,
            wall: TimeInterval(clock_gettime_nsec_np(CLOCK_REALTIME)) / 1_000_000_000
        )
    }
}

/// The flags of a rules file and how it lists identifiers, as one, so a salt is never used with another file's flags.
struct LoadedRules {
    let envelope: RulesEnvelope
    /// When the API was asked for them, in Unix seconds. Nil for a cache entry that doesn't say, which the SDK didn't
    /// write.
    let askedAt: TimeInterval?

    func isOlder(than askedAt: TimeInterval?) -> Bool {
        guard let askedAt else {
            return false
        }

        return self.askedAt.map { $0 < askedAt } ?? true
    }
}

/// What evaluations go by. It is replaced as a whole.
final class RulesState: @unchecked Sendable {
    /// No rules yet, and due.
    static let initial = RulesState(rules: nil, since: Moment(monotonic: 0, wall: 0), goodFor: 0)

    /// Nil when there are none.
    let rules: LoadedRules?
    /// When the rules were loaded, or the last load failed.
    let since: Moment
    /// For how many seconds after that evaluations don't load the rules. It can be infinite.
    let goodFor: TimeInterval
    /// Why the last load failed, or nil if it didn't.
    let error: Error?
    /// Keeps the next load away from the cache. A failed refresh sets it, since the cache still has the rules that the
    /// refresh was to replace, and a load from the API clears it.
    let mustAskAPI: Bool

    init(rules: LoadedRules?, since: Moment, goodFor: TimeInterval, error: Error? = nil, mustAskAPI: Bool = false) {
        self.rules = rules
        self.since = since
        self.goodFor = goodFor
        self.error = error
        self.mustAskAPI = mustAskAPI
    }

    /// Whether evaluations should load the rules, because their time or the wait after a failed load is over.
    ///
    /// That is so when either clock says it. Both times are taken anew with each load, so a wall clock that was set
    /// costs one load at most.
    func isDue(at now: Moment) -> Bool {
        if now.monotonic - since.monotonic >= goodFor {
            return true
        }

        guard goodFor < .infinity else {
            return false
        }

        let passed = now.wall - since.wall
        return passed >= goodFor || passed < -RuleStore.longestWait
    }
}

/// One load. The task that runs it writes the fields, and others read them after `ended`.
final class Load: @unchecked Sendable {
    /// The load that the running code is a part of, if any.
    @TaskLocal static var current: Load?

    let number: Int
    let isRefresh: Bool

    /// Set when the load has replaced the state. Evaluations don't wait until the rules are saved.
    let settled = Signal()
    let ended = Signal()

    var isFromAPI = false
    var error: Error?
    var cacheFailed = false

    init(number: Int, isRefresh: Bool) {
        self.number = number
        self.isRefresh = isRefresh
    }

    /// Whether a refresh that waited for this load has its result.
    var answersRefresh: Bool {
        isFromAPI || isRefresh
    }
}

/// Something that happens once, and that any number of tasks can wait for.
final class Signal: @unchecked Sendable {
    private let lock = NSLock()
    private var happened = false
    private var waiting: [UUID: CheckedContinuation<Bool, Never>] = [:]

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return happened
    }

    var waiterCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return waiting.count
    }

    func set() {
        lock.lock()
        happened = true
        let released = waiting.values
        waiting = [:]
        lock.unlock()

        released.forEach { $0.resume(returning: true) }
    }

    /// Waits until the signal is set. False if the calling task was cancelled before that.
    func wait() async -> Bool {
        let id = UUID()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { add($0, as: id) }
        } onCancel: {
            giveUp(id)
        }
    }

    /// Every continuation leaves `waiting` once, under the lock, so it is resumed exactly once.
    private func add(_ continuation: CheckedContinuation<Bool, Never>, as id: UUID) {
        lock.lock()
        // A task is marked as cancelled before its handler runs. If the handler came too early to find anything, that
        // shows here. If it comes later, it finds the continuation.
        guard !happened, !Task.isCancelled else {
            let result = happened
            lock.unlock()
            continuation.resume(returning: result)
            return
        }

        waiting[id] = continuation
        lock.unlock()
    }

    private func giveUp(_ id: UUID) {
        lock.lock()
        let continuation = waiting.removeValue(forKey: id)
        lock.unlock()

        continuation?.resume(returning: false)
    }
}

/// Passes on the first of several results, and drops the rest.
final class FirstResult<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<Value, Error>) {
        lock.lock()
        let first = continuation
        continuation = nil
        lock.unlock()

        first?.resume(with: result)
    }
}
