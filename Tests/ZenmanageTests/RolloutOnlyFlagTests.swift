import XCTest
@testable import Zenmanage

/// ZEN-2720: a flag with no value of its own and an active rollout is the state of a flag whose
/// only published value is rolling out. A context inside the rollout is served the rollout value,
/// and a context outside it gets the flag as missing.
final class RolloutOnlyFlagTests: XCTestCase {
    override func tearDown() {
        URLProtocolMock.requestHandler = nil
        URLProtocolMock.requestObserver = nil
        super.tearDown()
    }

    /// Everything a rules file can hold for a flag with no value of its own.
    private static let noValueOfItsOwn: [(name: String, target: String?)] = [
        ("an empty list", "[]"),
        ("an empty object", "{}"),
        ("null", "null"),
        ("no target at all", nil),
        ("no value", #"{"version":"1"}"#),
        ("an empty value", #"{"version":"1","value":[]}"#),
        ("an empty wrapper", #"{"version":"1","value":{"version":"1","value":{}}}"#),
        ("a null wrapper", #"{"version":"1","value":{"version":"1","value":null}}"#),
    ]

    private static let matchesUS =
        #""criteria":{"selector":"attribute","selector_subtype":"country","comparer":"equal","values":["US"]}"#

    private static func string(_ value: String) -> String {
        #"{"version":"1","value":{"version":"1","value":{"string":"\#(value)"}}}"#
    }

    private static func rule(_ value: String) -> String {
        #"{\#(matchesUS),"position":1,"value":{"version":"1","value":{"string":"\#(value)"}}}"#
    }

    private static func rollout(
        target: String = string("rolled-out"),
        rules: [String] = [],
        percentage: Int = 50
    ) -> String {
        #"{"target":\#(target),"rules":[\#(rules.joined(separator: ","))],"#
            + #""percentage":\#(percentage),"salt":"s","status":"active"}"#
    }

    private static func flag(
        key: String = "new-flag",
        target: String?,
        rules: [String] = [],
        rollout: String? = rollout()
    ) -> String {
        var json = #"{"version":"1","type":"string","key":"\#(key)","name":"\#(key)""#
        if let target {
            json += #","target":\#(target)"#
        }
        json += #","rules":[\#(rules.joined(separator: ","))]"#
        if let rollout {
            json += #","rollout":\#(rollout)"#
        }
        return json + "}"
    }

    private static let healthy = flag(key: "healthy", target: string("on"), rollout: nil)

    private static func rules(_ flags: [String]) -> String {
        #"{"version":"1","flags":["# + flags.joined(separator: ",") + "]}"
    }

    /// An identifier inside a 50% rollout with salt `s`, and one outside it.
    private static let inside = identifier(inBucket: true)
    private static let outside = identifier(inBucket: false)

    private static func identifier(inBucket wanted: Bool) -> String {
        (0..<1000).map { "user-\($0)" }.first {
            RolloutBucketer.isInBucket(salt: "s", contextIdentifier: $0, percentage: 50) == wanted
        }!
    }

    /// A client serving `file`, from a cache that already holds it (any request then fails the
    /// test) or downloaded from the API.
    private func manager(serving file: String, cachedFirst: Bool) throws -> FlagManager {
        let cache = InMemoryRuleCache()
        if cachedFirst {
            try cache.set("zenmanage_rules_v2", value: file, ttl: 3600)
        }

        URLProtocolMock.requestHandler = { request in
            if !cachedFirst {
                if request.url?.host == "api.zenmanage.com" {
                    return (makeHTTPResponse(url: request.url!), makeMetadataResponseJSON())
                }

                return (makeHTTPResponse(url: request.url!), Data(file.utf8))
            }

            XCTFail("The SDK asked for \(request.url?.absoluteString ?? "?") instead of using its cache")
            return (makeHTTPResponse(url: request.url!, statusCode: 404), Data())
        }

        return Zenmanage(configuration: try makeConfiguration(cache: cache)).flags()
    }

    /// Both ways the rules can arrive: from the cache, and downloaded.
    private func managers(serving file: String) throws -> [FlagManager] {
        [try manager(serving: file, cachedFirst: true), try manager(serving: file, cachedFirst: false)]
    }

    private func user(_ identifier: String, country: String = "US") -> Context {
        Context(type: "user", identifier: identifier, attributes: [Attribute("country", values: [country])])
    }

    func testItIsServedInsideTheRolloutAndMissingOutsideIt() async throws {
        for form in Self.noValueOfItsOwn {
            let file = Self.rules([Self.flag(target: form.target), Self.healthy])

            for flags in try managers(serving: file) {
                let inside = flags.withContext(user(Self.inside))
                let outside = flags.withContext(user(Self.outside))

                let served = try await inside.single("new-flag", defaultValue: "fallback")
                XCTAssertEqual(served.asString(), "rolled-out", form.name)
                let withoutDefault = try await inside.single("new-flag")
                XCTAssertEqual(withoutDefault.asString(), "rolled-out", form.name)
                let insideKeys = try await inside.all().map(\.key)
                XCTAssertEqual(insideKeys, ["new-flag", "healthy"], form.name)

                let fallback = try await outside.single("new-flag", defaultValue: "fallback")
                XCTAssertEqual(fallback.asString(), "fallback", form.name)
                do {
                    _ = try await outside.single("new-flag")
                    XCTFail("The flag has no value for a context outside the rollout: \(form.name)")
                } catch {
                    XCTAssertTrue("\(error)".contains("Flag not found"), form.name)
                }
                let outsideKeys = try await outside.all().map(\.key)
                XCTAssertEqual(outsideKeys, ["healthy"], form.name)
                let healthy = try await outside.single("healthy", defaultValue: "fallback")
                XCTAssertEqual(healthy.asString(), "on", form.name)
            }
        }
    }

    func testAContextWithNoIdentifierGetsTheDefault() async throws {
        let file = Self.rules([Self.flag(target: "[]", rollout: Self.rollout(percentage: 100)), Self.healthy])

        for flags in try managers(serving: file) {
            let fallback = try await flags.single("new-flag", defaultValue: "fallback")
            XCTAssertEqual(fallback.asString(), "fallback")
            let keys = try await flags.all().map(\.key)
            XCTAssertEqual(keys, ["healthy"])
        }
    }

    func testEveryoneWithAnIdentifierIsInsideAt100AndNobodyAt0() async throws {
        let everyone = Self.rules([Self.flag(target: "[]", rollout: Self.rollout(percentage: 100))])
        let nobody = Self.rules([Self.flag(target: "[]", rollout: Self.rollout(percentage: 0))])

        for flags in try managers(serving: everyone) {
            let served = try await flags.withContext(user(Self.outside)).single("new-flag", defaultValue: "fallback")
            XCTAssertEqual(served.asString(), "rolled-out")
        }

        for flags in try managers(serving: nobody) {
            let scoped = flags.withContext(user(Self.inside))
            let fallback = try await scoped.single("new-flag", defaultValue: "fallback")
            XCTAssertEqual(fallback.asString(), "fallback")
            let keys = try await scoped.all().map(\.key)
            XCTAssertTrue(keys.isEmpty)
        }
    }

    func testTheRulesOfTheRolloutApplyInsideIt() async throws {
        let file = Self.rules([
            Self.flag(target: "[]", rollout: Self.rollout(rules: [Self.rule("rollout-us")], percentage: 100)),
        ])

        for flags in try managers(serving: file) {
            let us = try await flags.withContext(user(Self.inside)).single("new-flag")
            XCTAssertEqual(us.asString(), "rollout-us")
            let elsewhere = try await flags.withContext(user(Self.inside, country: "DE")).single("new-flag")
            XCTAssertEqual(elsewhere.asString(), "rolled-out")
        }
    }

    func testTheRulesOfTheFlagItselfAreNotEvaluatedOutsideTheRollout() async throws {
        let file = Self.rules([Self.flag(target: "[]", rules: [Self.rule("base-rule")]), Self.healthy])

        for flags in try managers(serving: file) {
            let scoped = flags.withContext(user(Self.outside))

            let fallback = try await scoped.single("new-flag", defaultValue: "fallback")
            XCTAssertEqual(fallback.asString(), "fallback")
            let keys = try await scoped.all().map(\.key)
            XCTAssertEqual(keys, ["healthy"])
        }
    }

    func testARolloutValueTheSDKCantReadStillMakesTheFlagMissing() async throws {
        let unreadable = #"{"version":"1","value":{"version":"1","value":{"duration":"PT5S"}}}"#
        let file = Self.rules([Self.flag(target: "[]", rollout: Self.rollout(target: unreadable, percentage: 100)), Self.healthy])

        for flags in try managers(serving: file) {
            let scoped = flags.withContext(user(Self.inside))

            let fallback = try await scoped.single("new-flag", defaultValue: "fallback")
            XCTAssertEqual(fallback.asString(), "fallback")
            let keys = try await scoped.all().map(\.key)
            XCTAssertEqual(keys, ["healthy"])
        }
    }

    func testABaseValueTheSDKCantReadIsKeptSoARuleCanServeOverIt() async throws {
        let unreadable = #"{"version":"1","value":{"version":"1","value":{"duration":"PT5S"}}}"#
        let file = Self.rules([Self.flag(target: unreadable, rules: [Self.rule("ruled")], rollout: nil), Self.healthy])

        for flags in try managers(serving: file) {
            let us = try await flags.withContext(user(Self.outside)).single("new-flag", defaultValue: "fallback")
            XCTAssertEqual(us.asString(), "ruled")
            let elsewhere = try await flags.withContext(user(Self.outside, country: "DE")).single("new-flag", defaultValue: "fallback")
            XCTAssertEqual(elsewhere.asString(), "fallback")
        }
    }

    func testAJsonFlagsBareEmptyValueIsItsOwnValueNotAMissingOne() async throws {
        let rolloutValue = #"{"version":"1","value":{"version":"1","value":{"json":{"on":true}}}}"#

        for empty in ["{}", "[]"] {
            let flag = #"{"version":"1","type":"json","key":"config","name":"config","target":{"version":"1","value":\#(empty)},"#
                + #""rules":[],"rollout":\#(Self.rollout(target: rolloutValue))}"#

            for flags in try managers(serving: Self.rules([flag])) {
                let outside = try await flags.withContext(user(Self.outside)).single("config")
                XCTAssertEqual(outside.value, .json(empty == "{}" ? .object([:]) : .array([])), empty)

                let inside = try await flags.withContext(user(Self.inside)).single("config")
                XCTAssertEqual(inside.value, .json(.object(["on": .boolean(true)])), empty)
            }
        }
    }

    func testABaseValueWithNothingInItAndNoRolloutStillLetsARuleServeOverIt() async throws {
        let bases = [
            #"{"version":"1","value":null}"#,
            #"{"version":"1","value":{"version":"1","value":{}}}"#,
        ]

        for base in bases {
            let file = Self.rules([Self.flag(target: base, rules: [Self.rule("ruled")], rollout: nil), Self.healthy])

            for flags in try managers(serving: file) {
                let us = try await flags.withContext(user(Self.outside)).single("new-flag", defaultValue: "fallback")
                XCTAssertEqual(us.asString(), "ruled", base)
                let elsewhere = try await flags.withContext(user(Self.outside, country: "DE")).single("new-flag", defaultValue: "fallback")
                XCTAssertEqual(elsewhere.asString(), "fallback", base)
                let keys = try await flags.withContext(user(Self.outside, country: "DE")).all().map(\.key)
                XCTAssertEqual(keys, ["healthy"], base)
            }
        }
    }

    func testAFlagWithNoValueAndNoUsableRolloutIsDropped() async throws {
        let rollouts: [(name: String, rollout: String?)] = [
            ("no rollout", nil),
            ("a rollout with no target", #"{"rules":[],"percentage":100,"salt":"s","status":"active"}"#),
            ("an empty rollout target", Self.rollout(target: "[]", percentage: 100)),
        ]

        for form in rollouts {
            let file = Self.rules([Self.flag(target: "[]", rollout: form.rollout), Self.healthy])

            for flags in try managers(serving: file) {
                let scoped = flags.withContext(user(Self.inside))

                let fallback = try await scoped.single("new-flag", defaultValue: "fallback")
                XCTAssertEqual(fallback.asString(), "fallback", form.name)
                let keys = try await scoped.all().map(\.key)
                XCTAssertEqual(keys, ["healthy"], form.name)
            }
        }
    }

    func testARolloutWithNoValueOfItsOwnIsIgnoredAndTheBaseValueIsServed() async throws {
        let nothing = [
            "[]",
            "{}",
            "null",
            #"{"version":"1"}"#,
            #"{"version":"1","value":null}"#,
            #"{"version":"1","value":[]}"#,
            #"{"version":"1","value":{}}"#,
            #"{"version":"1","value":{"version":"1","value":{}}}"#,
            #"{"version":"1","value":{"version":"1","value":null}}"#,
        ]

        for target in nothing {
            // The rollout's rules are ignored with it: a context that matches one is served the base value.
            let rollout = Self.rollout(target: target, rules: [Self.rule("rollout-us")], percentage: 100)
            let file = Self.rules([Self.flag(target: Self.string("base"), rollout: rollout), Self.healthy])

            for flags in try managers(serving: file) {
                for identifier in [Self.inside, Self.outside] {
                    let scoped = flags.withContext(user(identifier))

                    let served = try await scoped.single("new-flag", defaultValue: "fallback")
                    XCTAssertEqual(served.asString(), "base", "\(target) \(identifier)")
                    let keys = try await scoped.all().map(\.key)
                    XCTAssertEqual(keys, ["new-flag", "healthy"], "\(target) \(identifier)")
                }
            }
        }
    }

    func testARolloutValueThatIsThereButMalformedIsNotIgnored() async throws {
        // `{"value": ...}` with a bare value is a target shape this SDK has always read, so it is not here.
        let malformed = [
            #""unexpected""#,
            #"["unexpected"]"#,
            #"{"version":"1","value":{"version":"1","value":"unexpected"}}"#,
        ]

        for target in malformed {
            let rollout = Self.rollout(target: target, percentage: 100)
            let file = Self.rules([Self.flag(target: Self.string("base"), rollout: rollout), Self.healthy])

            for flags in try managers(serving: file) {
                let scoped = flags.withContext(user(Self.inside))

                // However this release reads such a value, the rollout is not ignored: the base value
                // is not served to a context inside it.
                let served = try await scoped.single("new-flag", defaultValue: "fallback")
                XCTAssertNotEqual(served.asString(), "base", target)
            }
        }
    }

    func testARolloutWithNoTargetAtAllIsIgnoredToo() async throws {
        let rollout = #"{"rules":[],"percentage":100,"salt":"s","status":"active"}"#
        let file = Self.rules([Self.flag(target: Self.string("base"), rollout: rollout), Self.healthy])

        for flags in try managers(serving: file) {
            let served = try await flags.withContext(user(Self.inside)).single("new-flag", defaultValue: "fallback")
            XCTAssertEqual(served.asString(), "base")
        }
    }

    func testAnUnreadableRolloutValueStillMakesTheFlagMissingInsideTheRollout() async throws {
        let unreadable = #"{"version":"1","value":{"version":"1","value":{"duration":"PT5S"}}}"#
        let file = Self.rules([
            Self.flag(target: Self.string("base"), rollout: Self.rollout(target: unreadable)),
            Self.healthy,
        ])

        for flags in try managers(serving: file) {
            let inside = flags.withContext(user(Self.inside))
            let insideServed = try await inside.single("new-flag", defaultValue: "fallback")
            XCTAssertEqual(insideServed.asString(), "fallback")
            let insideKeys = try await inside.all().map(\.key)
            XCTAssertEqual(insideKeys, ["healthy"])

            let outside = flags.withContext(user(Self.outside))
            let outsideServed = try await outside.single("new-flag", defaultValue: "fallback")
            XCTAssertEqual(outsideServed.asString(), "base")
            let outsideKeys = try await outside.all().map(\.key)
            XCTAssertEqual(outsideKeys, ["new-flag", "healthy"])
        }
    }

    func testAJSONFlagWithABareEmptyRolloutValueStillServesIt() async throws {
        let flag = #"{"version":"1","type":"json","key":"config","name":"config","target":"#
            + #"{"version":"1","value":{"version":"1","value":{"json":{"on":true}}}},"rules":[],"rollout":"#
            + Self.rollout(target: #"{"version":"1","value":{}}"#, percentage: 100) + "}"

        for flags in try managers(serving: Self.rules([flag])) {
            let served = try await flags.withContext(user(Self.inside)).single("config")
            XCTAssertEqual(served.value, .json(.object([:])))
        }
    }

    func testTheFlagIsWrittenBackWithAnEmptyTarget() throws {
        let envelope = try JSONDecoder().decode(
            RulesEnvelope.self,
            from: Data(Self.rules([Self.flag(target: "[]")]).utf8)
        )
        let flag = try XCTUnwrap(envelope.flags.first)
        XCTAssertFalse(flag.hasOwnTarget)

        let written = try JSONEncoder().encode(flag)
        let readBack = try JSONDecoder().decode(Flag.self, from: written)

        XCTAssertFalse(readBack.hasOwnTarget)
        XCTAssertEqual(readBack, flag)
    }
}
