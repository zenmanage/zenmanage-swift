import Foundation
import XCTest
@testable import Zenmanage

/// What the tests about loading the rules serve when there are none.
let fallback = "default"
let hour: TimeInterval = 3600
let thirtyDays: TimeInterval = 30 * 24 * 3600

/// How long a test waits for something that must happen. Only a broken SDK, or a very slow machine, takes this long.
let patience: TimeInterval = 20

/// A value that several tasks and threads use.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        update { $0 }
    }

    @discardableResult
    func update<Result>(_ change: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try change(&stored)
    }
}

/// A clock that only goes when a test says so.
final class TestClock: @unchecked Sendable {
    private let moment = Locked(Moment(monotonic: 1000, wall: 1_800_000_000))

    var clock: RulesClock {
        RulesClock { self.moment.value }
    }

    var wall: TimeInterval {
        moment.value.wall
    }

    var date: Date {
        Date(timeIntervalSince1970: wall)
    }

    func advance(_ seconds: TimeInterval) {
        advance(monotonic: seconds, wall: seconds)
    }

    func advance(monotonic: TimeInterval = 0, wall: TimeInterval = 0) {
        moment.update { $0 = Moment(monotonic: $0.monotonic + monotonic, wall: $0.wall + wall) }
    }
}

/// Something a test waits for, or holds a load with.
final class Gate: @unchecked Sendable {
    private let state = Locked((isOpen: false, waiting: [CheckedContinuation<Void, Never>]()))

    func open() {
        let waiting = state.update { state in
            defer { state = (true, []) }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let isOpen = state.update { state in
                if !state.isOpen {
                    state.waiting.append(continuation)
                }
                return state.isOpen
            }
            if isOpen {
                continuation.resume()
            }
        }
    }
}

/// Stands in for the API. Each request gets the rules file `v1`, `v2` and so on, unless a test says otherwise.
final class FakeAPI: RulesSource, @unchecked Sendable {
    typealias Answer = @Sendable (Int) async throws -> String

    static let down = ZenmanageError.fetchRules("the API is down")

    private let count = Locked(0)
    private let answer: Locked<Answer>

    init(_ answer: @escaping Answer = { rulesFile("v\($0)") }) {
        self.answer = Locked(answer)
    }

    var requests: Int {
        count.value
    }

    func respond(_ answer: @escaping Answer) {
        self.answer.update { $0 = answer }
    }

    func goDown() {
        respond { _ in throw Self.down }
    }

    func comeBack() {
        respond { rulesFile("v\($0)") }
    }

    func getRules() async throws -> (envelope: RulesEnvelope, payload: Data) {
        let number = count.update { count in
            count += 1
            return count
        }
        let payload = Data(try await answer.value(number).utf8)

        return (try JSONDecoder().decode(RulesEnvelope.self, from: payload), payload)
    }
}

/// A cache that does what a test wants, on top of one that works.
final class TestCache: RuleCache, @unchecked Sendable {
    struct Save {
        let key: String
        let value: String
        let ttl: TimeInterval
    }

    let saves = Locked([Save]())
    let reads = Locked([String]())
    let onGet = Locked<(@Sendable () throws -> Void)?>(nil)
    let onSet = Locked<(@Sendable () throws -> Void)?>(nil)
    private let entries = Locked([String: String]())

    func get(_ key: String) throws -> String? {
        reads.update { $0.append(key) }
        try onGet.value?()
        return entries.value[key]
    }

    func set(_ key: String, value: String, ttl: TimeInterval) throws {
        try onSet.value?()
        saves.update { $0.append(Save(key: key, value: value, ttl: ttl)) }
        put(value, key: key)
    }

    /// As another process does it.
    func put(_ value: String?, key: String = RuleStore.cacheKey) {
        entries.update { $0[key] = value }
    }

    func delete(_ key: String) throws {
        put(nil, key: key)
    }

    func clear() throws {
        entries.update { $0 = [:] }
    }
}

/// A rules file with one string flag, `flag`, and optionally the time a cache entry has.
func rulesFile(_ value: String, askedAt: String? = nil) -> String {
    let time = askedAt.map { "\"zenmanage_asked_at\":\($0)," } ?? ""

    return """
    {\(time)"version":"1","flags":[{"version":"1","type":"string","key":"flag","name":"Flag",\
    "target":{"version":"1","value":{"version":"1","value":{"string":"\(value)"}}}}]}
    """
}

/// The rules file in a cache entry, as it arrived: without the time that the SDK adds.
func fileInEntry(of cache: any RuleCache) throws -> String {
    let entry = try XCTUnwrap(cache.get(RuleStore.cacheKey))
    let time = try XCTUnwrap(entry.range(of: #""zenmanage_asked_at":[0-9.]+,"#, options: .regularExpression))
    return entry.replacingCharacters(in: time, with: "")
}

func rulesFile(_ value: String, askedAt: TimeInterval) -> String {
    rulesFile(value, askedAt: "\(askedAt)")
}

/// A manager with all of the above, and what its store does.
struct Client {
    let store: RuleStore
    let flags: FlagManager

    init(
        _ api: any RulesSource,
        cache: any RuleCache = NullRuleCache(),
        ttl: TimeInterval = hour,
        clock: TestClock = TestClock(),
        logger: any ZenmanageLogger = NullLogger(),
        cacheTimeout: TimeInterval = 10
    ) throws {
        try self.init(api, cache: cache, ttl: ttl, rulesClock: clock.clock, logger: logger, cacheTimeout: cacheTimeout)
    }

    init(
        _ api: any RulesSource,
        cache: any RuleCache,
        ttl: TimeInterval,
        rulesClock: RulesClock,
        logger: any ZenmanageLogger = NullLogger(),
        cacheTimeout: TimeInterval = 10
    ) throws {
        store = RuleStore(
            source: api, cache: cache, cacheTTL: ttl, logger: logger, clock: rulesClock, cacheTimeout: cacheTimeout
        )
        // Its API client only reports usage, which is off.
        let configuration = try makeConfiguration()
        flags = FlagManager(
            apiClient: APIClient(configuration: configuration), ruleEngine: RuleEngine(), logger: logger, ruleStore: store
        )
    }

    /// The manager, copies of it, and a copy of a copy.
    var managers: [FlagManager] {
        [
            flags,
            flags.withContext(.single(type: "user", identifier: "u1")),
            flags.withDefaults(DefaultsCollection().set("other", string: "x")),
            flags.withContext(.single(type: "user", identifier: "u2")).withDefaults(DefaultsCollection()),
        ]
    }

    /// Returns when this many evaluations wait for the load in progress to have rules.
    func waitForEvaluations(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        await until("\(count) evaluations wait", file: file, line: line) {
            store.latestLoad?.settled.waiterCount == count
        }
    }

    /// Returns when this many callers wait for the load in progress to end.
    func waitForEnd(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        await until("\(count) callers wait for the end", file: file, line: line) {
            store.latestLoad?.ended.waiterCount == count
        }
    }
}

extension FlagManager {
    /// What `flag` is, or `default` when there are no rules.
    func read() async throws -> String {
        try await single("flag", defaultValue: fallback).asString()
    }
}

func until(
    _ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
) async {
    let deadline = Date().addingTimeInterval(patience)
    while !condition() {
        guard Date() < deadline else {
            return XCTFail("Waited too long until \(what)", file: file, line: line)
        }
        await Task.yield()
        try? await Task.sleep(nanoseconds: 100_000)
    }
}

/// The result of a task, or a failure and nil if it hangs.
func result<Value: Sendable>(
    of task: Task<Value, Error>, file: StaticString = #filePath, line: UInt = #line
) async throws -> Value {
    let ended = XCTestExpectation(description: "the task ends")
    Task {
        _ = await task.result
        ended.fulfill()
    }
    let outcome = await XCTWaiter().fulfillment(of: [ended], timeout: patience)
    guard outcome == .completed else {
        XCTFail("The call hangs", file: file, line: line)
        throw Hung()
    }

    return try await task.value
}

struct Hung: Error {}

func assertThrows<Value>(
    _ expected: Error, file: StaticString = #filePath, line: UInt = #line, _ call: () async throws -> Value
) async {
    do {
        _ = try await call()
        XCTFail("Expected an error", file: file, line: line)
    } catch {
        XCTAssertEqual("\(error)", "\(expected)", file: file, line: line)
    }
}
