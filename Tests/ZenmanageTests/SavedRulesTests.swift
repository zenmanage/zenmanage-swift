import XCTest
@testable import Zenmanage

/// The rules in the cache: what is saved, and when a load uses it.
final class SavedRulesTests: XCTestCase {
    private let api = FakeAPI()
    private let clock = TestClock()
    private let cache = TestCache()
    private let suiteName = "com.zenmanage.tests.\(UUID().uuidString)"

    override func tearDown() {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    /// Each built-in cache that saves something, on the test's clock.
    private func builtInCaches() throws -> [any RuleCache] {
        let date: () -> Date = { [clock] in clock.date }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))

        return [
            InMemoryRuleCache(now: date),
            UserDefaultsRuleCache(userDefaults: defaults, namespace: UUID().uuidString, now: date),
        ]
    }

    private func save(_ value: String, askedAt offset: TimeInterval = 0) {
        cache.put(rulesFile(value, askedAt: clock.wall + offset))
    }

    // MARK: Restarts

    func testARestartWithinTheTTLUsesTheSavedRulesForTheRestOfIt() async throws {
        for cache in try builtInCaches() {
            let api = FakeAPI()
            _ = try await Client(api, cache: cache, clock: clock).flags.read()

            clock.advance(hour - 100)
            let restarted = try Client(api, cache: cache, clock: clock)
            let served = try await restarted.flags.read()
            XCTAssertEqual(served, "v1")
            clock.advance(99)
            _ = try await restarted.flags.read()
            XCTAssertEqual(api.requests, 1, "\(cache)")

            clock.advance(1)
            let reloaded = try await restarted.flags.read()
            XCTAssertEqual(reloaded, "v2")
            XCTAssertEqual(api.requests, 2, "\(cache)")
        }
    }

    func testARestartPastTheTTLAsksTheAPIAndKeepsTheSavedRulesWhenThatFails() async throws {
        for (pastTTL, expected) in [(0, "v1"), (1, "v1"), (thirtyDays - 10, "v1"), (thirtyDays + 1, fallback)] {
            for cache in try builtInCaches() {
                let api = FakeAPI()
                _ = try await Client(api, cache: cache, clock: clock).flags.read()

                clock.advance(hour + pastTTL)
                api.goDown()
                let logger = RecordingLogger()
                let inOutage = try Client(api, cache: cache, clock: clock, logger: logger)
                for flags in inOutage.managers {
                    let served = try await flags.read()
                    XCTAssertEqual(served, expected, "\(pastTTL) \(cache)")
                }
                XCTAssertEqual(api.requests, 2)
                XCTAssertEqual(logger.warnings.count, 1)
                XCTAssertEqual(logger.warnings.first?.message.contains("old rules"), expected == "v1")

                api.comeBack()
                let served = try await Client(api, cache: cache, clock: clock).flags.read()
                XCTAssertEqual(served, "v3", "\(pastTTL) \(cache)")
            }
        }
    }

    func testWithoutATTLSavedRulesOnlyServeAnOutage() async throws {
        for cache in try builtInCaches() {
            let api = FakeAPI()
            _ = try await Client(api, cache: cache, ttl: 0, clock: clock).flags.read()
            let restarted = try await Client(api, cache: cache, ttl: 0, clock: clock).flags.read()
            XCTAssertEqual(restarted, "v2")

            clock.advance(thirtyDays - 10)
            api.goDown()
            let inOutage = try await Client(api, cache: cache, ttl: 0, clock: clock).flags.read()
            XCTAssertEqual(inOutage, "v2")
        }
    }

    // MARK: The entry

    func testAnEntrySaysWhenTheAPIWasAskedAndOutlivesTheTTL() async throws {
        let clock = clock
        let askedAt = clock.wall
        api.respond { _ in
            clock.advance(5)
            return " \n" + rulesFile("v1")
        }

        _ = try await Client(api, cache: cache, clock: clock).flags.read()

        let saved = try XCTUnwrap(cache.saves.value.first)
        XCTAssertEqual(cache.saves.value.count, 1)
        XCTAssertEqual(saved.key, "zenmanage_rules_v3")
        XCTAssertEqual(saved.ttl, hour + thirtyDays)
        // The rest of the file is as it arrived.
        XCTAssertEqual(saved.value, " \n" + rulesFile("v1", askedAt: askedAt))
        XCTAssertEqual(try JSONDecoder().decode(SavedTime.self, from: Data(saved.value.utf8)).askedAt, askedAt)
    }

    func testTheTTLOfAnEntryIsAlwaysOneThatACacheCanUse() async throws {
        let longest = TimeInterval(Int32.max)
        let cases: [(ttl: TimeInterval, expected: TimeInterval)] = [
            (0, thirtyDays), (-5, thirtyDays), (.nan, thirtyDays), (.infinity, longest), (1e300, longest), (longest, longest),
        ]
        for (ttl, expected) in cases {
            _ = try await Client(api, cache: cache, ttl: ttl, clock: clock).flags.refreshRules()
            XCTAssertEqual(cache.saves.value.last?.ttl, expected, "\(ttl)")

            for builtIn in try builtInCaches() {
                try await Client(api, cache: builtIn, ttl: ttl, clock: clock).flags.refreshRules()
                XCTAssertNotNil(try builtIn.get(RuleStore.cacheKey), "\(ttl) \(builtIn)")
            }
        }
    }

    func testTheEntriesOfOlderReleasesAreNeitherReadNorWritten() async throws {
        let oldKeys = ["zenmanage_rules", "zenmanage_rules_v2"]
        for key in oldKeys {
            cache.put(rulesFile(key), key: key)
        }

        let served = try await Client(api, cache: cache, clock: clock).flags.read()

        XCTAssertEqual(served, "v1")
        XCTAssertEqual(Set(cache.reads.value), ["zenmanage_rules_v3"])
        for key in oldKeys {
            XCTAssertEqual(try cache.get(key), rulesFile(key))
        }
    }

    func testAnEntryWithoutATimeCountsAsNew() async throws {
        for askedAt in [nil, "null"] {
            for ttl in [hour, 0] {
                let api = FakeAPI()
                cache.put(rulesFile("mine", askedAt: askedAt))
                let client = try Client(api, cache: cache, ttl: ttl, clock: clock)

                let served = try await client.flags.read()
                XCTAssertEqual(served, "mine")
                XCTAssertEqual(api.requests, 0)

                clock.advance(hour)
                let later = try await client.flags.read()
                XCTAssertEqual(later, ttl == 0 ? "mine" : "v1")
            }
        }
    }

    func testAnEntryWithATimeThatMakesNoSenseIsOld() async throws {
        for askedAt in ["\"yesterday\"", "true", "-3", "{}", "[]", "99999999999"] {
            let api = FakeAPI()
            cache.put(rulesFile("saved", askedAt: askedAt))
            let served = try await Client(api, cache: cache, clock: clock).flags.read()
            XCTAssertEqual(served, "v1", askedAt)

            api.goDown()
            cache.put(rulesFile("saved", askedAt: askedAt))
            let inOutage = try await Client(api, cache: cache, clock: clock).flags.read()
            XCTAssertEqual(inOutage, "saved", askedAt)
        }
    }

    func testAnEntryThatCannotBeReadIsReplaced() async throws {
        let entries: [(entry: String, warnings: Int)] = [
            ("", 0), ("null", 1), ("[]", 1), ("\"text\"", 1), ("{}", 1), (#"{"version":"1","flags":null}"#, 1),
            (#"{"version":"1","flags":"#, 1), (rulesFile("x", askedAt: "1e999"), 1),
        ]
        for (entry, warnings) in entries {
            let logger = RecordingLogger()
            cache.put(entry)

            let served = try await Client(FakeAPI(), cache: cache, clock: clock, logger: logger).flags.read()

            XCTAssertEqual(served, "v1", entry)
            XCTAssertLessThanOrEqual(logger.warnings.count, warnings, entry)
            XCTAssertTrue(logger.warnings.allSatisfy { $0.message.contains("rules") })
            XCTAssertEqual(try cache.get(RuleStore.cacheKey), rulesFile("v1", askedAt: clock.wall), entry)
        }
    }

    // MARK: Other processes

    func testAReloadUsesNewerRulesThatAnotherProcessSaved() async throws {
        let client = try Client(api, cache: cache, clock: clock)
        _ = try await client.flags.read()

        clock.advance(hour)
        save("theirs", askedAt: -600)
        let served = try await client.flags.read()
        XCTAssertEqual(served, "theirs")
        clock.advance(hour - 601)
        _ = try await client.flags.read()
        XCTAssertEqual(api.requests, 1)

        clock.advance(1)
        let reloaded = try await client.flags.read()
        XCTAssertEqual(reloaded, "v2")
    }

    func testAFailedReloadUsesNewerRulesThatAnotherProcessSavedEvenPastTheTTL() async throws {
        let client = try Client(api, cache: cache, clock: clock)
        _ = try await client.flags.read()

        save("theirs", askedAt: 60)
        clock.advance(2 * hour)
        api.goDown()
        let served = try await client.flags.read()

        XCTAssertEqual(served, "theirs")
        XCTAssertEqual(api.requests, 2)
    }

    func testAFailedReloadDoesNotTakeOlderRulesFromTheCache() async throws {
        let client = try Client(api, cache: cache, clock: clock)
        _ = try await client.flags.read()

        save("theirs", askedAt: -60)
        clock.advance(hour)
        api.goDown()
        let served = try await client.flags.read()

        XCTAssertEqual(served, "v1")
    }

    func testASlowLoadDoesNotPutOlderRulesBack() async throws {
        for isRefresh in [false, true] {
            let clock = TestClock()
            let cache = TestCache()
            let api = FakeAPI { _ in
                clock.advance(5)
                cache.put(rulesFile("theirs", askedAt: clock.wall - 2))
                return rulesFile("slow")
            }
            let client = try Client(api, cache: cache, clock: clock)

            if isRefresh {
                try await client.flags.refreshRules()
            }
            let served = try await client.flags.read()

            XCTAssertEqual(served, "theirs")
            XCTAssertTrue(cache.saves.value.isEmpty)

            // For the rest of their TTL.
            api.comeBack()
            clock.advance(hour - 3)
            _ = try await client.flags.read()
            XCTAssertEqual(api.requests, 1)
            clock.advance(1)
            let reloaded = try await client.flags.read()
            XCTAssertEqual(reloaded, "v2")
        }
    }

    /// A request that takes longer than the TTL. Theirs are due at once, but they are still the newer ones.
    func testNewerRulesOfAnotherProcessAreUsedEvenPastTheTTL() async throws {
        let clock = clock
        let cache = cache
        api.respond { _ in
            clock.advance(8)
            cache.put(rulesFile("theirs", askedAt: clock.wall - 7))
            return rulesFile("slow")
        }
        let client = try Client(api, cache: cache, ttl: 5, clock: clock)
        let served = try await client.flags.read()
        XCTAssertEqual(served, "theirs")

        api.comeBack()
        for _ in 1...3 {
            let reloaded = try await client.flags.read()
            XCTAssertEqual(reloaded, "v2")
        }
        XCTAssertEqual(api.requests, 2)
    }

    func testWithoutATTLNewerRulesOfAnotherProcessNeverExpireEither() async throws {
        let clock = clock
        let cache = cache
        api.respond { _ in
            clock.advance(5)
            cache.put(rulesFile("theirs", askedAt: clock.wall))
            return rulesFile("slow")
        }
        let client = try Client(api, cache: cache, ttl: 0, clock: clock)

        for _ in 1...2 {
            let served = try await client.flags.read()
            XCTAssertEqual(served, "theirs")
            clock.advance(10 * hour)
        }
        XCTAssertEqual(api.requests, 1)
    }

    func testALoadReplacesOlderRulesThatAnotherProcessSavedMeanwhile() async throws {
        let clock = clock
        let cache = cache
        let askedAt = clock.wall
        api.respond { _ in
            clock.advance(5)
            cache.put(rulesFile("theirs", askedAt: askedAt - 1))
            return rulesFile("mine")
        }

        let served = try await Client(api, cache: cache, clock: clock).flags.read()

        XCTAssertEqual(served, "mine")
        XCTAssertEqual(try cache.get(RuleStore.cacheKey), rulesFile("mine", askedAt: askedAt))
    }

    /// Newer rules that this release can't read don't stand in the way.
    func testALoadReplacesNewerRulesThatItCannotRead() async throws {
        cache.put("{\"zenmanage_asked_at\":\(clock.wall + 1)}")

        try await Client(api, cache: cache, clock: clock).flags.refreshRules()

        XCTAssertEqual(try cache.get(RuleStore.cacheKey), rulesFile("v1", askedAt: clock.wall))
    }

    func testATimeInTheFutureOnlyCountsWhenTwoClocksCanDifferByIt() async throws {
        for (ahead, expected) in [(30, "theirs"), (31, "v1")] as [(TimeInterval, String)] {
            save("theirs", askedAt: ahead)
            let client = try Client(FakeAPI(), cache: cache, clock: clock)

            try await client.flags.refreshRules()
            let served = try await client.flags.read()

            XCTAssertEqual(served, expected)
        }
    }

    func testADateThatWasSetBackDoesNotBringTheReplacedRulesBack() async throws {
        let client = try Client(api, cache: cache, clock: clock)
        _ = try await client.flags.read()

        clock.advance(monotonic: hour, wall: -20)
        let served = try await client.flags.read()

        XCTAssertEqual(served, "v2")
        XCTAssertEqual(try cache.get(RuleStore.cacheKey), rulesFile("v2", askedAt: clock.wall))
    }

    // MARK: Failed refreshes

    func testAFailedFirstRefreshUsesSavedRulesAndTheNextLoadStillAsks() async throws {
        save("saved")
        api.goDown()
        let client = try Client(api, cache: cache, clock: clock)

        await assertThrows(FakeAPI.down) { try await client.flags.refreshRules() }
        let served = try await client.flags.read()
        XCTAssertEqual(served, "saved")
        XCTAssertEqual(api.requests, 1)

        api.comeBack()
        clock.advance(31)
        let later = try await client.flags.read()
        XCTAssertEqual(later, "v2")
    }

    /// The refresh was to replace what another process saved before it, so that is no answer.
    func testAfterAFailedRefreshOnlyTheAPIIsAskedUntilItAnswers() async throws {
        let client = try Client(api, cache: cache, clock: clock)
        _ = try await client.flags.read()
        save("theirs", askedAt: 10)
        clock.advance(20)

        api.goDown()
        await assertThrows(FakeAPI.down) { try await client.flags.refreshRules() }
        for requests in 3...4 {
            clock.advance(31)
            let old = try await client.flags.read()
            XCTAssertEqual(old, "v1")
            XCTAssertEqual(api.requests, requests)
        }

        api.comeBack()
        clock.advance(31)
        let served = try await client.flags.read()
        XCTAssertEqual(served, "v5")
    }

    // MARK: Broken caches

    func testABrokenCacheCostsNoRulesAndIsLoggedOnceForEachLoad() async throws {
        struct Broken: Error {}
        for (failsToGet, failsToSet) in [(true, false), (false, true), (true, true)] {
            let cache = TestCache()
            let api = FakeAPI()
            let logger = RecordingLogger()
            if failsToGet {
                cache.onGet.update { $0 = { throw Broken() } }
            }
            if failsToSet {
                cache.onSet.update { $0 = { throw Broken() } }
            }
            let client = try Client(api, cache: cache, clock: clock, logger: logger)

            for load in 1...3 {
                let served = try await client.flags.read()
                XCTAssertEqual(served, "v\(load)")
                XCTAssertEqual(logger.warnings.count, load)
                clock.advance(hour)
            }
            try await client.flags.refreshRules()
            XCTAssertEqual(logger.warnings.count, 4)
            XCTAssertTrue(logger.warnings.allSatisfy { $0.message.contains("rules") && $0.metadata?["error"] != nil })
        }
    }

    func testABrokenCacheInAnOutageServesTheDefaults() async throws {
        cache.onGet.update { $0 = { throw ZenmanageError.cache("broken") } }
        api.goDown()

        let served = try await Client(api, cache: cache, clock: clock).flags.read()

        XCTAssertEqual(served, fallback)
    }

    /// One that never answers holds up one load for a while, and none after that.
    func testACacheThatNeverAnswersDoesNotStopTheLoads() async throws {
        for blocksWrites in [false, true] {
            let cache = TestCache()
            let api = FakeAPI()
            let logger = RecordingLogger()
            let answer = DispatchSemaphore(value: 0)
            let calls = Locked(0)
            let block: @Sendable () -> Void = {
                calls.update { $0 += 1 }
                answer.wait()
            }
            let hook = blocksWrites ? cache.onSet : cache.onGet
            hook.update { $0 = block }
            let client = try Client(api, cache: cache, clock: clock, logger: logger, cacheTimeout: 0.05)
            let flags = client.flags

            for load in 1...3 {
                let served = try await result(of: Task { try await flags.read() })
                XCTAssertEqual(served, "v\(load)")
                clock.advance(hour)
            }
            XCTAssertEqual(calls.value, 1, "no thread is lost to each load")
            XCTAssertEqual(logger.warnings.count, 3)

            // It works again as soon as it answers.
            hook.update { $0 = nil }
            answer.signal()
            var isSaved = false
            for _ in 0..<2000 where !isSaved {
                try await flags.refreshRules()
                isSaved = cache.saves.value.last?.value.contains("\"v\(api.requests)\"") == true
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertTrue(isSaved)
            // What was not saved in time is not saved late, over newer rules.
            XCTAssertFalse(cache.saves.value.contains { $0.value.contains("\"v2\"") || $0.value.contains("\"v3\"") })
        }
    }
}
