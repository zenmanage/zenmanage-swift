import XCTest
@testable import Zenmanage

/// ZEN-2694: a flag of a known type whose value this SDK can't read is treated as missing, so
/// `single()` serves the default and `all()` leaves it out, wherever the unreadable value sits:
/// the base target, a matched rule or the rollout.
final class UnreadableFlagValueTests: XCTestCase {
    override func tearDown() {
        URLProtocolMock.requestHandler = nil
        URLProtocolMock.requestObserver = nil
        super.tearDown()
    }

    /// A `{"version":"1","value":<payload>}` wrapper whose payload no flag value shape matches.
    private static let unreadable = #"{"version":"1","value":{"duration":"PT5S"}}"#

    private static func readable(_ string: String) -> String {
        #"{"version":"1","value":{"string":"\#(string)"}}"#
    }

    private static let matchesUS =
        #""criteria":{"selector":"attribute","selector_subtype":"country","comparer":"equal","values":["US"]}"#

    private static func flag(
        key: String = "odd",
        target: String,
        rules: [String] = [],
        rollout: String? = nil
    ) -> String {
        var json = #"{"version":"1","type":"string","key":"\#(key)","name":"\#(key)","target":{"version":"1","value":\#(target)},"#
        json += #""rules":[\#(rules.joined(separator: ","))]"#
        if let rollout {
            json += #","rollout":\#(rollout)"#
        }
        return json + "}"
    }

    private static func rule(position: Int, value: String) -> String {
        #"{\#(matchesUS),"position":\#(position),"value":\#(value)}"#
    }

    private static func rollout(target: String, rules: [String] = [], percentage: Int) -> String {
        #"{"target":{"version":"1","value":\#(target)},"rules":[\#(rules.joined(separator: ","))],"#
            + #""percentage":\#(percentage),"salt":"s","status":"active"}"#
    }

    private static let readableFlag = flag(key: "fine", target: readable("served"))

    private static func rules(_ flags: [String]) -> String {
        #"{"version":"1","flags":["# + flags.joined(separator: ",") + "]}"
    }

    private func manager(cached file: String, logger: any ZenmanageLogger = NullLogger()) throws -> FlagManager {
        let cache = InMemoryRuleCache()
        try cache.set("zenmanage_rules_v2", value: file, ttl: 3600)

        URLProtocolMock.requestHandler = { request in
            XCTFail("The SDK asked for \(request.url?.absoluteString ?? "?") instead of using its cache")
            return (makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        let configuration = try ZenmanageConfiguration(
            environmentToken: "mob_test_key",
            cache: cache,
            enableUsageReporting: false,
            logger: logger,
            urlSession: makeURLSession()
        )

        return Zenmanage(configuration: configuration).flags()
    }

    private let us = Context(type: "user", identifier: "u1", attributes: [Attribute("country", values: ["US"])])
    private let elsewhere = Context(type: "user", identifier: "u1", attributes: [Attribute("country", values: ["DE"])])

    private func assertMissing(_ flags: FlagManager, _ message: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let fallback = try await flags.single("odd", defaultValue: "fallback")
        XCTAssertEqual(fallback.asString(), "fallback", message, file: file, line: line)

        let all = try await flags.all()
        XCTAssertEqual(all.map(\.key), ["fine"], message, file: file, line: line)

        let fine = try await flags.single("fine", defaultValue: "fallback")
        XCTAssertEqual(fine.asString(), "served", message, file: file, line: line)
    }

    func testAnUnreadableBaseValueIsMissing() async throws {
        let flags = try manager(cached: Self.rules([Self.flag(target: Self.unreadable), Self.readableFlag]))

        try await assertMissing(flags, "base value")
    }

    func testAnUnreadableBaseValueIsMissingForEveryKnownType() async throws {
        for type in ["boolean", "string", "number", "json"] {
            let odd = #"{"version":"1","type":"\#(type)","key":"odd","name":"odd","target":{"version":"1","value":\#(Self.unreadable)}}"#
            let flags = try manager(cached: Self.rules([odd, Self.readableFlag]))

            try await assertMissing(flags, type)
        }
    }

    func testAnUnreadableBaseValueFallsBackToTheDefaultsCollectionThenThrows() async throws {
        let flags = try manager(cached: Self.rules([Self.flag(target: Self.unreadable)]))

        let collected = try await flags
            .withDefaults(DefaultsCollection().set("odd", string: "from the collection"))
            .single("odd")
        XCTAssertEqual(collected.asString(), "from the collection")

        do {
            _ = try await flags.single("odd")
            XCTFail("Expected an evaluation error")
        } catch let error as ZenmanageError {
            guard case .evaluation = error else {
                return XCTFail("Expected an evaluation error, got \(error)")
            }
        }
    }

    func testAnUnreadableBaseValueWithoutAMatchedRuleIsMissingEvenWhenARuleIsReadable() async throws {
        let rules = [Self.rule(position: 1, value: Self.readable("us"))]
        let flags = try manager(cached: Self.rules([Self.flag(target: Self.unreadable, rules: rules), Self.readableFlag]))

        try await assertMissing(flags.withContext(elsewhere), "no rule matched")
    }

    func testAReadableRuleValueIsServedOverAnUnreadableBaseValue() async throws {
        let rules = [Self.rule(position: 1, value: Self.readable("us"))]
        let flags = try manager(cached: Self.rules([Self.flag(target: Self.unreadable, rules: rules)])).withContext(us)

        let single = try await flags.single("odd", defaultValue: "fallback")
        XCTAssertEqual(single.asString(), "us")

        let all = try await flags.all()
        XCTAssertEqual(all.map { $0.asString() }, ["us"])
    }

    func testAnUnreadableMatchedRuleValueIsMissing() async throws {
        let rules = [Self.rule(position: 1, value: Self.unreadable)]
        let flags = try manager(cached: Self.rules([Self.flag(target: Self.readable("base"), rules: rules), Self.readableFlag]))

        try await assertMissing(flags.withContext(us), "matched rule")
    }

    func testAnUnreadableRuleValueThatDoesNotMatchLeavesTheBaseValueServed() async throws {
        let rules = [Self.rule(position: 1, value: Self.unreadable)]
        let flags = try manager(cached: Self.rules([Self.flag(target: Self.readable("base"), rules: rules)])).withContext(elsewhere)

        let single = try await flags.single("odd", defaultValue: "fallback")
        XCTAssertEqual(single.asString(), "base")

        let all = try await flags.all()
        XCTAssertEqual(all.map { $0.asString() }, ["base"])
    }

    func testAnUnreadableRolloutValueIsMissingInsideTheRolloutOnly() async throws {
        let inside = Self.rollout(target: Self.unreadable, percentage: 100)
        let flags = try manager(cached: Self.rules([Self.flag(target: Self.readable("base"), rollout: inside), Self.readableFlag]))

        try await assertMissing(flags.withContext(Context(type: "user", identifier: "u1")), "inside the rollout")

        // No identifier, so nobody is inside the rollout and the base value is served.
        let anonymous = try await flags.single("odd", defaultValue: "fallback")
        XCTAssertEqual(anonymous.asString(), "base")
    }

    func testAnUnreadableRolloutRuleValueIsMissing() async throws {
        let rollout = Self.rollout(
            target: Self.readable("new"),
            rules: [Self.rule(position: 1, value: Self.unreadable)],
            percentage: 100
        )
        let flags = try manager(cached: Self.rules([Self.flag(target: Self.readable("base"), rollout: rollout), Self.readableFlag]))

        try await assertMissing(flags.withContext(us), "rollout rule")
    }

    func testAnUnreadableBaseValueDoesNotHideAReadableRolloutValue() async throws {
        let rollout = Self.rollout(target: Self.readable("new"), percentage: 100)
        let flags = try manager(cached: Self.rules([Self.flag(target: Self.unreadable, rollout: rollout)]))
            .withContext(Context(type: "user", identifier: "u1"))

        let flag = try await flags.single("odd", defaultValue: "fallback")
        XCTAssertEqual(flag.asString(), "new")
    }

    func testADownloadedUnreadableValueIsMissing() async throws {
        let file = Self.rules([Self.flag(target: Self.unreadable), Self.readableFlag])

        URLProtocolMock.requestHandler = { request in
            if request.url?.host == "api.zenmanage.com" {
                return (makeHTTPResponse(url: request.url!), makeMetadataResponseJSON())
            }

            return (makeHTTPResponse(url: request.url!), Data(file.utf8))
        }

        let cache = InMemoryRuleCache()
        let flags = Zenmanage(configuration: try makeConfiguration(cache: cache)).flags()

        try await assertMissing(flags, "downloaded")
        // The file is cached as it arrived, so a later release can still read what this one can't.
        XCTAssertEqual(try cache.get("zenmanage_rules_v2"), file)
    }
}
