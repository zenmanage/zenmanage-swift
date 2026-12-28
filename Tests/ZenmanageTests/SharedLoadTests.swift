import XCTest
@testable import Zenmanage

/// Callers at the same time, cancellation, and what a load may have to do with its caller, the cache and the logger.
final class SharedLoadTests: XCTestCase {
    private let api = FakeAPI()
    private let clock = TestClock()

    /// Makes requests wait until the test opens the gate.
    private func hold(_ api: FakeAPI, failing: Bool = false) -> (arrived: Gate, answer: Gate) {
        let arrived = Gate()
        let answer = Gate()
        api.respond { number in
            arrived.open()
            await answer.wait()
            if failing {
                throw FakeAPI.down
            }
            return rulesFile("v\(number)")
        }
        return (arrived, answer)
    }

    private func read(_ flags: FlagManager) -> Task<String, Error> {
        Task { try await flags.read() }
    }

    private func refresh(_ flags: FlagManager) -> Task<String, Error> {
        Task {
            try await flags.refreshRules()
            return try await flags.read()
        }
    }

    // MARK: Sharing

    func testEvaluationsShareTheFirstLoad() async throws {
        for failing in [false, true] {
            let api = FakeAPI()
            let (arrived, answer) = hold(api, failing: failing)
            let client = try Client(api, clock: clock)

            let calls = (0..<12).map { read(client.managers[$0 % 4]) }
            await arrived.wait()
            // All but the one that started the load.
            await client.waitForEvaluations(11)
            answer.open()

            for call in calls {
                let served = try await result(of: call)
                XCTAssertEqual(served, failing ? fallback : "v1")
            }
            XCTAssertEqual(api.requests, 1)
        }
    }

    func testDuringAReloadOtherEvaluationsGetTheOldRulesAtOnce() async throws {
        for failing in [false, true] {
            let api = FakeAPI()
            let clock = TestClock()
            let client = try Client(api, clock: clock)
            _ = try await client.flags.read()

            let (arrived, answer) = hold(api, failing: failing)
            clock.advance(hour)
            let first = read(client.flags)
            await arrived.wait()
            for flags in client.managers {
                let served = try await result(of: read(flags))
                XCTAssertEqual(served, "v1")
            }
            XCTAssertFalse(client.store.latestLoad?.ended.isSet ?? true)

            answer.open()
            let served = try await result(of: first)
            XCTAssertEqual(served, failing ? "v1" : "v2")
            XCTAssertEqual(api.requests, 2)
        }
    }

    func testEvaluationsAreReleasedWhenTheRulesAreInMemoryAndTheFirstWhenTheyAreSaved() async throws {
        let cache = TestCache()
        let saving = Gate()
        let isSaved = DispatchSemaphore(value: 0)
        cache.onSet.update {
            $0 = {
                saving.open()
                isSaved.wait()
            }
        }
        let (arrived, answer) = hold(api)
        let client = try Client(api, cache: cache, clock: clock)
        let firstHasReturned = Locked(false)

        let first = Task {
            let served = try await client.flags.read()
            firstHasReturned.update { $0 = true }
            return served
        }
        await arrived.wait()
        let waiting = read(client.flags)
        await client.waitForEvaluations(1)
        answer.open()

        let released = try await result(of: waiting)
        XCTAssertEqual(released, "v1")
        await saving.wait()
        let duringTheSave = try await result(of: read(client.flags))
        XCTAssertEqual(duringTheSave, "v1")
        XCTAssertFalse(firstHasReturned.value)

        isSaved.signal()
        let served = try await result(of: first)
        XCTAssertEqual(served, "v1")
        XCTAssertEqual(cache.saves.value.count, 1)
    }

    // MARK: Refreshes

    func testARefreshDuringALoadMakesItsOwnRequest() async throws {
        for isReload in [false, true] {
            let api = FakeAPI()
            let clock = TestClock()
            let client = try Client(api, clock: clock)
            if isReload {
                _ = try await client.flags.read()
                clock.advance(hour)
            }
            let before = api.requests
            let (arrived, answer) = hold(api)

            let evaluation = read(client.flags)
            await arrived.wait()
            let refreshed = refresh(client.managers[1])
            // The evaluation that started the load, and the refresh.
            await client.waitForEnd(2)
            XCTAssertEqual(api.requests, before + 1)
            answer.open()

            let served = try await result(of: refreshed)
            _ = try await result(of: evaluation)
            XCTAssertEqual(served, "v\(before + 2)")
            XCTAssertEqual(api.requests, before + 2)
        }
    }

    func testRefreshesThatWaitForAnotherShareTheNextRequest() async throws {
        for failing in [false, true] {
            let api = FakeAPI()
            let logger = RecordingLogger()
            let (arrived, answer) = hold(api, failing: failing)
            let client = try Client(api, clock: clock, logger: logger)

            let first = refresh(client.flags)
            await arrived.wait()
            let others = (0..<5).map { refresh(client.managers[$0 % 4]) }
            await client.waitForEnd(6)
            answer.open()

            for call in [first] + others {
                do {
                    let served = try await result(of: call)
                    XCTAssertFalse(failing)
                    XCTAssertTrue(call == first || served == "v2", served)
                } catch {
                    XCTAssertTrue(failing)
                    XCTAssertEqual(error as? ZenmanageError, FakeAPI.down)
                }
            }
            XCTAssertEqual(api.requests, 2)
            XCTAssertEqual(logger.warnings.count, failing ? 2 : 0)
        }
    }

    /// A load that only read the cache is no answer to a refresh, and neither is one that failed before it.
    func testARefreshAfterALoadThatDidNotReachTheAPIAsks() async throws {
        let cache = TestCache()
        let reading = Gate()
        let isRead = DispatchSemaphore(value: 0)
        cache.put(rulesFile("saved", askedAt: clock.wall))
        cache.onGet.update {
            $0 = {
                reading.open()
                isRead.wait()
            }
        }
        let client = try Client(api, cache: cache, clock: clock)

        let evaluation = read(client.flags)
        await reading.wait()
        let refreshes = (0..<3).map { _ in refresh(client.flags) }
        await client.waitForEnd(4)
        cache.onGet.update { $0 = nil }
        isRead.signal()

        let served = try await result(of: evaluation)
        XCTAssertEqual(served, "saved")
        for call in refreshes {
            let refreshed = try await result(of: call)
            XCTAssertEqual(refreshed, "v1")
        }
        XCTAssertEqual(api.requests, 1)
    }

    /// While a refresh waits, another automatic load can start and end first. Only a result from the API will do.
    func testWhichLoadsAnswerARefresh() {
        for (isRefresh, isFromAPI, expected) in [(false, false, false), (false, true, true), (true, false, true)] {
            let load = Load(number: 1, isRefresh: isRefresh)
            load.isFromAPI = isFromAPI
            XCTAssertEqual(load.answersRefresh, expected)
        }
    }

    // MARK: Cancellation

    func testACancelledCallerStopsWaitingAtOnceAndTheLoadGoesOn() async throws {
        for cancelsFirst in [true, false] {
            let api = FakeAPI()
            let logger = RecordingLogger()
            let (arrived, answer) = hold(api)
            let client = try Client(api, clock: clock, logger: logger)
            let first = read(client.flags)
            await arrived.wait()
            let second = read(client.flags)
            await client.waitForEvaluations(1)

            let (cancelled, other) = cancelsFirst ? (first, second) : (second, first)
            cancelled.cancel()
            let unloaded = try await result(of: cancelled)
            XCTAssertEqual(unloaded, fallback)
            answer.open()

            let served = try await result(of: other)
            XCTAssertEqual(served, "v1")
            XCTAssertEqual(api.requests, 1)
            XCTAssertTrue(logger.warnings.isEmpty)
        }
    }

    func testWhenEveryCallerIsCancelledTheNextOneGetsTheResult() async throws {
        for failing in [false, true] {
            let api = FakeAPI()
            let logger = RecordingLogger()
            let (arrived, answer) = hold(api, failing: failing)
            let client = try Client(api, clock: clock, logger: logger)
            let calls = (0..<4).map { read(client.managers[$0]) }
            await arrived.wait()
            await client.waitForEvaluations(3)

            calls.forEach { $0.cancel() }
            for call in calls {
                _ = try await result(of: call)
            }
            XCTAssertTrue(logger.warnings.isEmpty)

            let next = read(client.flags)
            await client.waitForEvaluations(1)
            answer.open()
            let served = try await result(of: next)
            XCTAssertEqual(served, failing ? fallback : "v1")
            XCTAssertEqual(api.requests, 1)
            await until("the load has ended") { client.store.latestLoad?.ended.isSet == true }
            XCTAssertEqual(logger.warnings.count, failing ? 1 : 0)
        }
    }

    func testWhatACancelledCallerGetsWithoutRules() async throws {
        let (arrived, answer) = hold(api)
        let client = try Client(api, clock: clock)
        let first = read(client.flags)
        await arrived.wait()

        let single = Task { try await client.flags.single("flag") }
        let all = Task { try await client.flags.all() }
        await client.waitForEvaluations(2)
        let refresh = Task { try await client.flags.refreshRules() }
        await client.waitForEnd(2)
        single.cancel()
        all.cancel()
        refresh.cancel()

        await assertThrows(
            ZenmanageError.evaluation("Flag not found: flag (cancelled before the rules were loaded)")
        ) { try await result(of: single) }
        await assertThrows(CancellationError()) { try await result(of: all) }
        await assertThrows(CancellationError()) { try await result(of: refresh) }

        answer.open()
        _ = try await result(of: first)
        XCTAssertEqual(api.requests, 1)
    }

    func testARefreshThatIsCancelledDuringItsOwnLoadDoesNotStopIt() async throws {
        let (arrived, answer) = hold(api)
        let client = try Client(api, clock: clock)
        let call = refresh(client.flags)
        await arrived.wait()
        await client.waitForEnd(1)

        call.cancel()
        await assertThrows(CancellationError()) { try await result(of: call) }

        answer.open()
        let served = try await result(of: read(client.flags))
        XCTAssertEqual(served, "v1")
        XCTAssertEqual(api.requests, 1)
    }

    /// Runs when its task is cancelled already.
    private func cancelled<Value: Sendable>(_ call: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let isCancelled = Gate()
        let task = Task {
            await isCancelled.wait()
            return try await call()
        }
        task.cancel()
        isCancelled.open()
        return try await result(of: task)
    }

    func testACancelledCallerWithoutRulesIsCancelledDuringTheWaitToo() async throws {
        api.goDown()
        let flags = try Client(api, clock: clock).flags
        _ = try await flags.read()

        let served = try await cancelled { try await flags.read() }
        XCTAssertEqual(served, fallback)
        await assertThrows(CancellationError()) { try await cancelled { try await flags.all().count } }
        await assertThrows(ZenmanageError.evaluation("Flag not found: flag (rules failed to load: the API is down)")) {
            try await cancelled { try await flags.single("flag").key }
        }
        XCTAssertEqual(api.requests, 1)
    }

    func testACancelledCallerGetsTheRulesThatAreThereAndStartsNoLoad() async throws {
        let client = try Client(api, clock: clock)
        let flags = client.flags

        let without = try await cancelled { try await flags.read() }
        XCTAssertEqual(without, fallback)
        await assertThrows(CancellationError()) { try await cancelled { try await flags.all().count } }
        await assertThrows(CancellationError()) { try await cancelled { try await flags.refreshRules() } }
        XCTAssertEqual(api.requests, 0)

        _ = try await flags.read()
        clock.advance(hour)
        let old = try await cancelled { try await flags.read() }
        XCTAssertEqual(old, "v1")
        let all = try await cancelled { try await flags.all().map(\.key) }
        XCTAssertEqual(all, ["flag"])
        XCTAssertEqual(api.requests, 1)
    }

    /// The one that starts a reload has rules, so it doesn't lose them.
    func testACancelledReloadServesTheOldRules() async throws {
        let client = try Client(api, clock: clock)
        _ = try await client.flags.read()
        let (arrived, answer) = hold(api)
        clock.advance(hour)

        let call = Task { try await client.flags.all().map { $0.asString() } }
        await arrived.wait()
        call.cancel()

        let served = try await result(of: call)
        XCTAssertEqual(served, ["v1"])
        answer.open()
    }

    /// Cancelling at any moment, also while a continuation is stored, resumes it once. A second time would crash.
    func testCancellingAndLoadingAtTheSameMoment() async throws {
        for _ in 0..<500 {
            let signal = Signal()
            let tasks = (0..<4).map { _ in Task { await signal.wait() } }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { signal.set() }
                group.addTask { tasks.prefix(2).forEach { $0.cancel() } }
            }

            for (number, task) in tasks.enumerated() {
                let happened = await task.value
                XCTAssertTrue(happened || number < 2)
            }
            XCTAssertEqual(signal.waiterCount, 0)
        }
    }

    /// Nothing else would end this wait, so a cancellation that gets lost makes it hang.
    func testACancellationIsNeverLost() async throws {
        for number in 0..<500 {
            let signal = Signal()
            let task = Task<Bool, Error> { await signal.wait() }
            for _ in 0..<(number % 4) {
                await Task.yield()
            }
            task.cancel()

            let happened = try await result(of: task)
            XCTAssertFalse(happened)
            XCTAssertEqual(signal.waiterCount, 0)
        }
    }

    // MARK: What a load has of its caller

    private enum Request {
        @TaskLocal static var id: String?
    }

    @MainActor
    func testALoadHasNothingOfItsCaller() async throws {
        let seen = Locked([String]())
        let note: @Sendable (String) -> Void = { place in
            seen.update { $0.append("\(place) \(Thread.isMainThread) \(Request.id ?? "-") \(Task.isCancelled)") }
        }
        let cache = TestCache()
        cache.onGet.update { $0 = { note("get") } }
        cache.onSet.update { $0 = { note("set") } }
        let priority = Locked<TaskPriority?>(nil)
        api.respond { number in
            note("api")
            priority.update { $0 = Task.currentPriority }
            return rulesFile("v\(number)")
        }
        let client = try Client(api, cache: cache, clock: clock)

        let call = Task(priority: .background) {
            try await Request.$id.withValue("mine") { try await client.flags.read() }
        }
        _ = try await result(of: call)

        XCTAssertEqual(seen.value, ["get", "api", "get", "set"].map { "\($0) false - false" })
        XCTAssertEqual(priority.value, .userInitiated)
    }

    /// The main thread is free while a load is in progress, and callers on it are served.
    @MainActor
    func testTheMainThreadIsNeverBlocked() async throws {
        let (arrived, answer) = hold(api)
        let client = try Client(api, clock: clock)
        let calls = (0..<3).map { _ in Task { @MainActor in try await client.flags.read() } }
        await arrived.wait()
        await client.waitForEvaluations(2)

        let ran = expectation(description: "the main queue runs")
        DispatchQueue.main.async { ran.fulfill() }
        await fulfillment(of: [ran], timeout: patience)

        answer.open()
        for call in calls {
            let served = try await result(of: call)
            XCTAssertEqual(served, "v1")
        }
    }

    // MARK: Lifetime

    private final class Weak {
        private(set) weak var value: RuleStore?

        init(_ value: RuleStore?) {
            self.value = value
        }
    }

    func testALoadGoesOnForWhoeverWaitsWhenTheManagerIsGone() async throws {
        let (arrived, answer) = hold(api)
        var client: Client? = try Client(api, clock: clock)
        let store = Weak(client?.store)
        let call = read(try XCTUnwrap(client).flags)
        await arrived.wait()
        client = nil
        answer.open()

        let served = try await result(of: call)
        XCTAssertEqual(served, "v1")
        await until("the store is released") { store.value == nil }
    }

    func testALoadThatNobodyWaitsForKeepsNothingAliveAfterwards() async throws {
        let cache = TestCache()
        let (arrived, answer) = hold(api)
        var client: Client? = try Client(api, cache: cache, clock: clock)
        let store = Weak(client?.store)
        let call = read(try XCTUnwrap(client).flags)
        await arrived.wait()
        call.cancel()
        _ = try await result(of: call)
        client = nil
        XCTAssertNotNil(store.value)

        answer.open()
        await until("the store is released") { store.value == nil }
        // For the next start of the app.
        XCTAssertEqual(cache.saves.value.count, 1)
    }

    // MARK: The cache and the logger

    /// Calls `flags` from code that isn't asynchronous, and waits for it, as an app's cache or logger might.
    private static func block<Value: Sendable>(on call: @escaping @Sendable () async throws -> Value) -> Result<Value, Error>? {
        let answer = Locked<Result<Value, Error>?>(nil)
        let isDone = DispatchSemaphore(value: 0)
        Task {
            do {
                let value = try await call()
                answer.update { $0 = .success(value) }
            } catch {
                answer.update { $0 = .failure(error) }
            }
            isDone.signal()
        }
        _ = isDone.wait(timeout: .now() + patience / 2)
        return answer.value
    }

    private static let refused = ZenmanageError.fetchRules(
        "refreshRules() can't be called by the cache or the logger while the rules are being loaded"
    )

    func testACacheThatEvaluatesOrRefreshesDuringALoadGetsWhatThereIs() async throws {
        let cache = TestCache()
        let client = try Client(api, cache: cache, clock: clock, cacheTimeout: patience)
        let flags = client.flags
        let served = Locked([String]())
        let refusals = Locked(0)
        let reenter: @Sendable () -> Void = {
            let value = try? Self.block { try await flags.read() }?.get()
            served.update { $0.append(value ?? "nothing") }
            if case let .failure(error) = Self.block(on: { try await flags.refreshRules() }),
               error as? ZenmanageError == Self.refused
            {
                refusals.update { $0 += 1 }
            }
        }
        cache.onGet.update { $0 = reenter }
        cache.onSet.update { $0 = reenter }

        let first = try await result(of: read(flags))
        XCTAssertEqual(first, "v1")
        // Before the request, and then twice while the rules are saved.
        XCTAssertEqual(served.value, [fallback, "v1", "v1"])
        XCTAssertEqual(refusals.value, 3)

        clock.advance(hour)
        let second = try await result(of: read(flags))
        XCTAssertEqual(second, "v2")
        XCTAssertEqual(served.value, [fallback, "v1", "v1", "v1", "v2", "v2"])
        XCTAssertEqual(api.requests, 2)
    }

    private final class CallingLogger: ZenmanageLogger, @unchecked Sendable {
        let onEntry = Locked<(@Sendable (String) -> Void)?>(nil)

        func debug(_ message: String, metadata: [String: String]?) { onEntry.value?(message) }
        func info(_ message: String, metadata: [String: String]?) { onEntry.value?(message) }
        func warn(_ message: String, metadata: [String: String]?) { onEntry.value?(message) }
        func error(_ message: String, metadata: [String: String]?) { onEntry.value?(message) }
    }

    func testALoggerThatEvaluatesOrRefreshesDuringALoadGetsWhatThereIs() async throws {
        let logger = CallingLogger()
        let client = try Client(api, cache: TestCache(), clock: clock, logger: logger)
        let flags = client.flags
        let served = Locked([String]())
        logger.onEntry.update {
            $0 = { message in
                let value = try? Self.block { try await flags.read() }?.get()
                let refreshed = Self.block { try await flags.refreshRules() }
                let isRefused = if case .failure = refreshed { true } else { false }
                served.update { $0.append("\(message): \(value ?? "nothing") \(isRefused)") }
            }
        }

        _ = try await result(of: read(flags))
        clock.advance(hour)
        api.goDown()
        _ = try await result(of: read(flags))

        XCTAssertEqual(served.value, [
            "Fetching rules from API: \(fallback) true",
            "Fetching rules from API: v1 true",
            "Failed to load rules, keeping the old rules: v1 true",
        ])
        XCTAssertEqual(api.requests, 2)
    }

    /// Work that the cache starts and leaves behind is like any other caller once the load is over.
    func testWorkThatALoadLeavesBehindCanRefreshAfterwards() async throws {
        let cache = TestCache()
        let client = try Client(api, cache: cache, clock: clock)
        let flags = client.flags
        let isOver = Gate()
        let left = Locked<Task<String, Error>?>(nil)
        cache.onSet.update {
            $0 = {
                left.update { task in
                    task = task ?? Task {
                        await isOver.wait()
                        try await flags.refreshRules()
                        return try await flags.read()
                    }
                }
            }
        }

        _ = try await result(of: read(flags))
        isOver.open()
        let served = try await result(of: XCTUnwrap(left.value))

        XCTAssertEqual(served, "v2")
    }
}
