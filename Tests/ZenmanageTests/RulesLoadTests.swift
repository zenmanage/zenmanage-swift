import XCTest
@testable import Zenmanage

/// When the rules are loaded, and what evaluations get when that fails. One caller at a time.
final class RulesLoadTests: XCTestCase {
    private let api = FakeAPI()
    private let clock = TestClock()

    override func tearDown() {
        URLProtocolMock.requestHandler = nil
        super.tearDown()
    }

    private func assertAll(
        _ client: Client, serve expected: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        for (number, flags) in client.managers.enumerated() {
            let served = try await flags.read()
            XCTAssertEqual(served, expected, "manager \(number)", file: file, line: line)
        }
    }

    // MARK: Shared state

    func testAManagerAndItsCopiesShareTheRulesWhicheverLoadsThem() async throws {
        for first in 0..<4 {
            let api = FakeAPI()
            let client = try Client(api)
            // Copies from before the load.
            let managers = client.managers

            let loaded = try await managers[first].read()
            XCTAssertEqual(loaded, "v1")
            for flags in managers + client.managers {
                let served = try await flags.read()
                XCTAssertEqual(served, "v1")
            }
            XCTAssertEqual(api.requests, 1)

            try await managers[3 - first].refreshRules()
            for flags in managers {
                let served = try await flags.read()
                XCTAssertEqual(served, "v2")
            }
            XCTAssertEqual(api.requests, 2)
        }
    }

    func testAManagerAndItsCopiesShareTheMarkerOfTheRules() async throws {
        let digest = try XCTUnwrap(IdentifierMatching.sha256(salt: "s").listedForm(of: "u1"))
        api.respond { number in
            let marker = number == 1 ? "" : #""identifier_hash":{"algorithm":"sha256","salt":"s"},"#
            let listed = number == 1 ? "u1" : digest
            return """
            {\(marker)"version":"1","flags":[{"version":"1","type":"string","key":"flag","name":"Flag",
            "target":{"version":"1","value":{"version":"1","value":{"string":"other"}}},
            "rules":[{"criteria":{"selector":"context","comparer":"equal","values":[{"identifier":"\(listed)","type":null}]},
            "value":{"version":"1","value":{"string":"match \(number)"}}}]}]}
            """
        }
        let client = try Client(api)
        let copy = client.managers[1]

        let raw = try await copy.read()
        try await client.flags.refreshRules()
        let hashed = try await copy.read()

        XCTAssertEqual([raw, hashed], ["match 1", "match 2"])
    }

    // MARK: Reload and wait

    func testTheRulesAreLoadedAgainAfterTheTTL() async throws {
        let client = try Client(api, clock: clock)
        try await assertAll(client, serve: "v1")

        clock.advance(hour - 1)
        try await assertAll(client, serve: "v1")
        XCTAssertEqual(api.requests, 1)

        clock.advance(1)
        try await assertAll(client, serve: "v2")
        XCTAssertEqual(api.requests, 2)
    }

    func testAfterAFailedLoadNoEvaluationAsksUntilTheWaitIsOver() async throws {
        for (ttl, wait) in [(hour, 30.0), (10, 10)] {
            let api = FakeAPI()
            let clock = TestClock()
            api.goDown()
            let client = try Client(api, ttl: ttl, clock: clock)
            let managers = client.managers

            for requests in 1...2 {
                for flags in managers {
                    let served = try await flags.read()
                    XCTAssertEqual(served, fallback)
                }
                clock.advance(wait - 1)
                try await assertAll(client, serve: fallback)
                XCTAssertEqual(api.requests, requests, "TTL \(ttl)")
                clock.advance(2)
            }

            api.comeBack()
            for flags in managers {
                let served = try await flags.read()
                XCTAssertEqual(served, "v3")
            }
            XCTAssertEqual(api.requests, 3, "TTL \(ttl)")
        }
    }

    func testTheOldRulesStayWhenAReloadFails() async throws {
        for (ttl, wait) in [(hour, 30.0), (10, 10)] {
            for cache in [NullRuleCache(), TestCache()] as [any RuleCache] {
                let api = FakeAPI()
                let clock = TestClock()
                let client = try Client(api, cache: cache, ttl: ttl, clock: clock)
                try await assertAll(client, serve: "v1")

                api.goDown()
                clock.advance(ttl)
                try await assertAll(client, serve: "v1")
                clock.advance(wait - 1)
                try await assertAll(client, serve: "v1")
                XCTAssertEqual(api.requests, 2, "TTL \(ttl)")

                clock.advance(2)
                try await assertAll(client, serve: "v1")
                XCTAssertEqual(api.requests, 3, "TTL \(ttl)")

                api.comeBack()
                clock.advance(wait + 1)
                try await assertAll(client, serve: "v4")
                XCTAssertEqual(api.requests, 4, "TTL \(ttl)")
            }
        }
    }

    func testWithoutATTLRulesInMemoryNeverExpireAndTheWaitIsThirtySeconds() async throws {
        for ttl in [0, -5, -.infinity, .nan] as [TimeInterval] {
            let api = FakeAPI()
            let clock = TestClock()
            api.goDown()
            let client = try Client(api, cache: TestCache(), ttl: ttl, clock: clock)

            try await assertAll(client, serve: fallback)
            clock.advance(29)
            try await assertAll(client, serve: fallback)
            XCTAssertEqual(api.requests, 1, "TTL \(ttl)")

            api.comeBack()
            clock.advance(2)
            try await assertAll(client, serve: "v2")
            clock.advance(100 * 365 * 24 * hour)
            try await assertAll(client, serve: "v2")
            XCTAssertEqual(api.requests, 2, "TTL \(ttl)")
        }
    }

    func testAnEnormousTTLDoesNotOverflow() async throws {
        for ttl in [.infinity, .greatestFiniteMagnitude, 1e18] as [TimeInterval] {
            let api = FakeAPI()
            let clock = TestClock()
            let client = try Client(api, ttl: ttl, clock: clock)

            try await assertAll(client, serve: "v1")
            clock.advance(50 * 365 * 24 * hour)
            try await assertAll(client, serve: "v1")
            XCTAssertEqual(api.requests, 1)
        }
    }

    // MARK: Clocks

    /// The monotonic clock of some systems stands still while a device sleeps, and the date can be set.
    func testRulesAreDueWhenEitherClockSaysSo() async throws {
        let client = try Client(api, clock: clock)
        try await assertAll(client, serve: "v1")

        clock.advance(wall: hour)
        try await assertAll(client, serve: "v2")

        clock.advance(monotonic: hour)
        try await assertAll(client, serve: "v3")

        api.goDown()
        clock.advance(wall: hour)
        try await assertAll(client, serve: "v3")
        clock.advance(wall: 31)
        try await assertAll(client, serve: "v3")
        XCTAssertEqual(api.requests, 5)
    }

    func testADateThatWasSetCostsOneLoadAtMost() async throws {
        for (seconds, requests) in [(-20, 1), (-31, 2), (-4_000_000, 2), (4_000_000, 2)] as [(TimeInterval, Int)] {
            let api = FakeAPI()
            let clock = TestClock()
            let client = try Client(api, clock: clock)
            try await assertAll(client, serve: "v1")

            clock.advance(wall: seconds)
            try await assertAll(client, serve: "v\(requests)")
            clock.advance(hour - 60)
            try await assertAll(client, serve: "v\(requests)")
            XCTAssertEqual(api.requests, requests, "\(seconds)")
        }
    }

    func testTheRealClocksGoOn() async throws {
        let first = RulesClock.system.now()
        try await Task.sleep(nanoseconds: 2_000_000)
        let second = RulesClock.system.now()

        XCTAssertGreaterThan(second.monotonic, first.monotonic)
        XCTAssertLessThan(second.monotonic - first.monotonic, 60)
        XCTAssertEqual(second.wall, Date().timeIntervalSince1970, accuracy: 60)
    }

    // MARK: Refresh

    func testARefreshIgnoresTheWait() async throws {
        api.goDown()
        let client = try Client(api, clock: clock)
        try await assertAll(client, serve: fallback)

        api.comeBack()
        try await client.flags.refreshRules()

        try await assertAll(client, serve: "v2")
        clock.advance(hour - 1)
        try await assertAll(client, serve: "v2")
        XCTAssertEqual(api.requests, 2)
    }

    func testAFailedRefreshThrowsKeepsTheOldRulesAndStartsTheWaitAgain() async throws {
        let client = try Client(api, cache: InMemoryRuleCache(now: { [clock] in clock.date }), clock: clock)
        try await assertAll(client, serve: "v1")

        api.goDown()
        await assertThrows(FakeAPI.down) { try await client.flags.refreshRules() }
        try await assertAll(client, serve: "v1")

        clock.advance(20)
        await assertThrows(FakeAPI.down) { try await client.flags.refreshRules() }
        clock.advance(29)
        try await assertAll(client, serve: "v1")
        XCTAssertEqual(api.requests, 3)

        // The rules in the cache are still within their TTL, but the app wanted others. So this asks the API.
        api.comeBack()
        clock.advance(2)
        try await assertAll(client, serve: "v4")
        XCTAssertEqual(api.requests, 4)
    }

    func testAFailedLoadAfterAFailedRefreshStillLeavesTheNextOneToTheAPI() async throws {
        let client = try Client(api, cache: TestCache(), clock: clock)
        try await assertAll(client, serve: "v1")

        api.goDown()
        await assertThrows(FakeAPI.down) { try await client.flags.refreshRules() }
        for requests in 3...4 {
            clock.advance(31)
            try await assertAll(client, serve: "v1")
            XCTAssertEqual(api.requests, requests)
        }
    }

    func testAFailedFirstRefreshStartsTheWait() async throws {
        api.goDown()
        let client = try Client(api, clock: clock)

        await assertThrows(FakeAPI.down) { try await client.flags.refreshRules() }
        clock.advance(29)
        try await assertAll(client, serve: fallback)
        XCTAssertEqual(api.requests, 1)

        clock.advance(2)
        try await assertAll(client, serve: fallback)
        XCTAssertEqual(api.requests, 2)
    }

    // MARK: What callers get

    func testAllServesTheDefaultsInKeyOrderWhenThereAreNoRules() async throws {
        api.goDown()
        let client = try Client(api, clock: clock)
        let defaults = DefaultsCollection().set("b", bool: true).set("c", int: 3).set("a", string: "x").set("d", json: [1])

        for _ in 1...2 {
            let served = try await client.flags.withDefaults(defaults).all()
            XCTAssertEqual(served.map(\.key), ["a", "b", "c", "d"])
            XCTAssertEqual(served.map(\.type), [.string, .boolean, .number, .json])
            XCTAssertEqual(served.first?.asString(), "x")

            let empty = try await client.flags.all()
            XCTAssertTrue(empty.isEmpty)
        }
        XCTAssertEqual(api.requests, 1)
    }

    func testAllListsOnlyTheFlagsInTheRules() async throws {
        let client = try Client(api, clock: clock)
        let flags = client.flags.withDefaults(DefaultsCollection().set("a", string: "x"))

        let loaded = try await flags.all()
        api.goDown()
        clock.advance(hour)
        let old = try await flags.all()

        XCTAssertEqual(loaded.map(\.key), ["flag"])
        XCTAssertEqual(old.map(\.key), ["flag"])
        XCTAssertEqual(old.first?.asString(), "v1")
    }

    func testSingleWithoutAnyDefaultNamesTheLoadError() async throws {
        let client = try Client(api, clock: clock)
        await assertThrows(ZenmanageError.evaluation("Flag not found: missing")) {
            try await client.flags.single("missing")
        }

        let failing = FakeAPI()
        failing.goDown()
        let other = try Client(failing, clock: clock)
        // The second one is during the wait.
        for _ in 1...2 {
            await assertThrows(
                ZenmanageError.evaluation("Flag not found: missing (rules failed to load: the API is down)")
            ) {
                try await other.flags.single("missing")
            }
        }
        XCTAssertEqual(failing.requests, 1)
    }

    // MARK: Logs

    func testAFailedLoadIsLoggedOnce() async throws {
        for hasRules in [false, true] {
            for atOnce in [false, true] {
                let api = FakeAPI()
                let clock = TestClock()
                let logger = RecordingLogger()
                let client = try Client(api, clock: clock, logger: logger)
                if hasRules {
                    _ = try await client.flags.read()
                    clock.advance(hour)
                }
                api.goDown()

                if atOnce {
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        for number in 0..<12 {
                            let flags = client.managers[number % 4]
                            group.addTask { _ = try await flags.read() }
                        }
                        try await group.waitForAll()
                    }
                } else {
                    for flags in client.managers.prefix(3) {
                        _ = try await flags.read()
                    }
                }

                let served = hasRules ? "keeping the old rules" : "falling back to configured defaults"
                XCTAssertEqual(logger.warnings.map(\.message), ["Failed to load rules, \(served)"])
                XCTAssertEqual(logger.warnings.first?.metadata, ["error": "the API is down"])
            }
        }
    }

    func testEachFailedRefreshIsLoggedOnceToo() async throws {
        api.goDown()
        let logger = RecordingLogger()
        let client = try Client(api, clock: clock, logger: logger)

        for _ in 1...2 {
            await assertThrows(FakeAPI.down) { try await client.flags.refreshRules() }
        }

        XCTAssertEqual(logger.warnings.count, 2)
    }

    // MARK: With real requests

    /// What iOS does to the request of an app that goes to the background.
    func testARequestThatIsBrokenOffIsAFailedLoadLikeAnyOther() async throws {
        let requests = Locked(0)
        for error in [URLError.networkConnectionLost, .cancelled, .timedOut] {
            requests.update { $0 = 0 }
            URLProtocolMock.requestHandler = { _ in
                requests.update { $0 += 1 }
                throw URLError(error)
            }
            let logger = RecordingLogger()
            let configuration = try ZenmanageConfiguration(
                environmentToken: "mob_test_key",
                cache: NullRuleCache(),
                enableUsageReporting: false,
                logger: logger,
                urlSession: makeURLSession()
            )
            let flags = Zenmanage(configuration: configuration).flags()

            for _ in 1...3 {
                let served = try await flags.read()
                XCTAssertEqual(served, fallback)
            }

            XCTAssertEqual(requests.value, 3, "one load of three attempts")
            XCTAssertEqual(logger.warnings.filter { $0.message.hasPrefix("Failed to load rules") }.count, 1)
            XCTAssertTrue(logger.warnings.allSatisfy { $0.message.contains("rules") })
        }
    }
}
