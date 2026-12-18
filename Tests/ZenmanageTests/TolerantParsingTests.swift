import XCTest
@testable import Zenmanage

/// ZEN-2635 and ZEN-2636: a rules file the SDK doesn't fully understand costs only the flag
/// it can't read, and a rollout percentage outside 0 to 100 is clamped.
final class TolerantParsingTests: XCTestCase {
    override func tearDown() {
        URLProtocolMock.requestHandler = nil
        URLProtocolMock.requestObserver = nil
        super.tearDown()
    }

    /// Flags that make `Flag.init(from:)` fail, each as the JSON of one entry in `flags`.
    private static let unreadableFlags: [(name: String, json: String)] = [
        ("no target", #"{"version":"1","type":"string","key":"broken","name":"Broken"}"#),
        ("empty target", #"{"version":"1","type":"string","key":"broken","name":"Broken","target":[]}"#),
        ("null target", #"{"version":"1","type":"string","key":"broken","name":"Broken","target":null}"#),
        ("target without a value", #"{"version":"1","type":"string","key":"broken","name":"Broken","target":{}}"#),
        ("no type", #"{"version":"1","key":"broken","name":"Broken","target":{"value":"a"}}"#),
        ("no key", #"{"version":"1","type":"string","name":"Broken","target":{"value":"a"}}"#),
        ("a rule without a value", #"{"version":"1","type":"string","key":"broken","name":"Broken","target":{"value":"a"},"rules":[{}]}"#),
        ("an incomplete rollout", #"{"version":"1","type":"string","key":"broken","name":"Broken","target":{"value":"a"},"rollout":{"target":{"value":"b"}}}"#),
        ("a rollout that is not an object", #"{"version":"1","type":"string","key":"broken","name":"Broken","target":{"value":"a"},"rollout":"active"}"#),
        ("not an object", #""broken""#),
        ("null", "null"),
    ]

    private static let readableFlag =
        #"{"version":"1","type":"string","key":"fine","name":"Fine","target":{"value":"served"}}"#

    private static func rules(_ flags: [String]) -> String {
        #"{"version":"1","flags":["# + flags.joined(separator: ",") + "]}"
    }

    private static func rolloutRules(percentage: Int) -> String {
        rules([
            #"{"version":"1","type":"string","key":"gradual","name":"Gradual","target":{"value":"old"},"#
                + #""rollout":{"target":{"value":"new"},"rules":[],"percentage":\#(percentage),"salt":"s","status":"active"}}"#
        ])
    }

    /// A client whose rules come from the cache, so any request it makes is a cache it threw away.
    private func manager(cached file: String, logger: any ZenmanageLogger = NullLogger()) throws -> (FlagManager, InMemoryRuleCache) {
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

        return (Zenmanage(configuration: configuration).flags(), cache)
    }

    private func assertOnlyTheUnreadableFlagIsMissing(_ flags: FlagManager, _ name: String) async throws {
        let fine = try await flags.single("fine")
        XCTAssertEqual(fine.asString(), "served", name)

        let fallback = try await flags.single("broken", defaultValue: "fallback")
        XCTAssertEqual(fallback.asString(), "fallback", name)

        let all = try await flags.all()
        XCTAssertEqual(all.map(\.key), ["fine"], name)
    }

    func testAnUnreadableCachedFlagIsTreatedAsMissing() async throws {
        for flag in Self.unreadableFlags {
            // First in the list, so a decoder that stops at the failure would lose the good flag.
            let file = Self.rules([flag.json, Self.readableFlag])
            let (flags, cache) = try manager(cached: file)

            try await assertOnlyTheUnreadableFlagIsMissing(flags, flag.name)
            XCTAssertEqual(try cache.get("zenmanage_rules_v2"), file, flag.name)
        }
    }

    func testAnUnreadableDownloadedFlagIsTreatedAsMissing() async throws {
        for flag in Self.unreadableFlags {
            let file = Self.rules([flag.json, Self.readableFlag])

            URLProtocolMock.requestHandler = { request in
                if request.url?.host == "api.zenmanage.com" {
                    return (makeHTTPResponse(url: request.url!), makeMetadataResponseJSON())
                }

                return (makeHTTPResponse(url: request.url!), Data(file.utf8))
            }

            let cache = InMemoryRuleCache()
            let flags = Zenmanage(configuration: try makeConfiguration(cache: cache)).flags()

            try await assertOnlyTheUnreadableFlagIsMissing(flags, flag.name)
            // The file is cached as it arrived, so a later release can still read what this one skipped.
            XCTAssertEqual(try cache.get("zenmanage_rules_v2"), file, flag.name)
        }
    }

    func testASkippedFlagIsLoggedWithItsKey() async throws {
        let logger = RecordingLogger()
        let (flags, _) = try manager(cached: Self.rules([Self.unreadableFlags[0].json, Self.readableFlag]), logger: logger)

        _ = try await flags.all()

        XCTAssertEqual(logger.warnings.count, 1)
        XCTAssertEqual(logger.warnings.first?.metadata?["key"], "broken")
    }

    func testARolloutPercentageAbove100IncludesEveryoneWithAnIdentifier() async throws {
        let (flags, _) = try manager(cached: Self.rolloutRules(percentage: 150))

        for identifier in ["a", "b", "c", "d", "e"] {
            let flag = try await flags.withContext(.single(type: "user", identifier: identifier)).single("gradual")
            XCTAssertEqual(flag.asString(), "new", identifier)
        }

        let anonymous = try await flags.single("gradual")
        XCTAssertEqual(anonymous.asString(), "old")
    }

    func testARolloutPercentageBelow0IncludesNobody() async throws {
        let (flags, _) = try manager(cached: Self.rolloutRules(percentage: -50))
        let scoped = flags.withContext(.single(type: "user", identifier: "a"))

        let single = try await scoped.single("gradual")
        XCTAssertEqual(single.asString(), "old")

        let all = try await scoped.all()
        XCTAssertEqual(all.map { $0.asString() }, ["old"])
    }
}
