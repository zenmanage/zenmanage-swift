import Foundation
import XCTest
@testable import Zenmanage

private let salt = "0123456789abcdef0123456789abcdef"
private let cacheKey = "zenmanage_rules_v3"

/// Digests of the examples in the hashed identifier format, all made with `salt`.
private enum Digest {
    static let user123 = "713c00343f48e46d8df004d15f113adefc282f0ee4f911978ac1e5eee565dd63"
    static let alice = "b1e9eb041fcabf4b96691134e65f11b0d6b22a2783af6f57bb588e921671fe2a"
}

private final class WarningLogger: ZenmanageLogger {
    private(set) var warnings: [String] = []

    func debug(_ message: String, metadata: [String: String]?) {}
    func info(_ message: String, metadata: [String: String]?) {}
    func warn(_ message: String, metadata: [String: String]?) { warnings.append(message) }
    func error(_ message: String, metadata: [String: String]?) {}
}

/// A string flag that serves `match` to whom its one rule matches and `fallback` to everyone else.
private func flag(_ key: String, selector: String, comparer: String, values: [(String, String?)]) -> String {
    let listed = values
        .map { identifier, type in
            "{ \"identifier\": \"\(identifier)\", \"type\": \(type.map { "\"\($0)\"" } ?? "null") }"
        }
        .joined(separator: ", ")

    return """
    { "version": "1", "type": "string", "key": "\(key)", "name": "\(key)",
      "target": { "version": "1", "value": { "version": "1", "value": { "string": "fallback" } } },
      "rules": [ {
        "criteria": { "selector": "\(selector)", "selector_subtype": null, "comparer": "\(comparer)", "values": [\(listed)] },
        "position": 1,
        "value": { "version": "1", "value": { "string": "match" } }
      } ] }
    """
}

private func rulesFile(marker: String?, flags: [String]) -> String {
    let field = marker.map { "\"identifier_hash\": \($0)," } ?? ""

    return "{ \"version\": \"2026-02-24\", \(field) \"flags\": [\(flags.joined(separator: ","))] }"
}

private let supportedMarker = "{ \"algorithm\": \"sha256\", \"salt\": \"\(salt)\" }"

private func identifierFlags(user123: String, alice: String) -> [String] {
    [
        flag("ctx-equal", selector: "context", comparer: "equal", values: [(user123, nil)]),
        flag("ctx-notequal", selector: "context", comparer: "notequal", values: [(user123, nil)]),
        flag("ctx-in", selector: "context", comparer: "in", values: [(alice, nil), (user123, "user")]),
        flag("ctx-notin", selector: "context", comparer: "notin", values: [(alice, nil), (user123, "user")]),
        flag("seg-in", selector: "segment", comparer: "in", values: [(alice, "user"), (user123, nil)]),
        flag("seg-notin", selector: "segment", comparer: "notin", values: [(alice, "user"), (user123, nil)]),
    ]
}

private let hashedFile = rulesFile(marker: supportedMarker, flags: identifierFlags(user123: Digest.user123, alice: Digest.alice))
private let rawFile = rulesFile(marker: nil, flags: identifierFlags(user123: "user-123", alice: "alice@example.com"))

/// What every identifier flag of `identifierFlags` serves this context, from a cached file.
private func served(_ file: String, to context: Context?, logger: any ZenmanageLogger = NullLogger()) async throws -> [String: String] {
    let cache = InMemoryRuleCache()
    try cache.set(cacheKey, value: file, ttl: 3600)
    URLProtocolMock.requestHandler = { _ in throw URLError(.notConnectedToInternet) }

    let configuration = try ZenmanageConfiguration(
        environmentToken: "mob_test_key",
        cache: cache,
        enableUsageReporting: false,
        logger: logger,
        urlSession: makeURLSession()
    )
    var flags = Zenmanage(configuration: configuration).flags()

    if let context {
        flags = flags.withContext(context)
    }

    return Dictionary(uniqueKeysWithValues: try await flags.all().map { ($0.key, $0.asString()) })
}

private func matching(_ keys: [String]) -> [String: String] {
    let all = ["ctx-equal", "ctx-notequal", "ctx-in", "ctx-notin", "seg-in", "seg-notin"]

    return Dictionary(uniqueKeysWithValues: all.map { ($0, keys.contains($0) ? "match" : "fallback") })
}

/// Serves the metadata and then `file` as the rules file.
private func serveFromAPI(_ file: String) {
    URLProtocolMock.requestHandler = { request in
        let url = try XCTUnwrap(request.url)
        let body = url.path == "/v1/flag-json" ? makeMetadataResponseJSON() : Data(file.utf8)

        return (makeHTTPResponse(url: url), body)
    }
}

final class HashedIdentifierTests: XCTestCase {
    private let user123 = Context(type: "user", identifier: "user-123")
    private let stranger = Context(type: "user", identifier: "user-456")

    override func tearDown() {
        URLProtocolMock.requestHandler = nil
        super.tearDown()
    }

    func testDigestVectors() {
        let vectors: [(salt: String, identifier: String, digest: String)] = [
            (salt, "user-123", Digest.user123),
            (salt, "alice@example.com", Digest.alice),
            (salt, "Alice@example.com", "8604eedc393f685684a24591a7db2341900a115bf77872b0a38d2c4553c359de"),
            (salt, "j\u{00FC}rgen-\u{1F600}", "bc8f579e2970c047f464d0be6675fda9c079e6ecb9393065b8502fec30ecaa2b"),
            (salt, "ju\u{0308}rgen-\u{1F600}", "e1eb3cdc87d434721d16145826d0e6e054c6fd14e831dd4c530d07a8ff0d4e34"),
            (salt, " user-123", "72e6d1fd45e32ea0a198ddcdf216ffaeddc9c6071e202c4fe746752ecc1f9da4"),
            (salt, "user-123 ", "1e3b1ac7e6a051467c3dc76366c49466212b09bd2b16698f15a18bafac1a331d"),
            ("S\u{00E4}lz:with colons \u{2713}", "user-123", "dcde83363aa499be5ee0da1d85285c40202326cd9ed5427e57745a2dd41c766f"),
        ]

        for vector in vectors {
            XCTAssertEqual(
                IdentifierMatching.sha256(salt: vector.salt).listedForm(of: vector.identifier),
                vector.digest,
                vector.identifier
            )
        }
    }

    func testMarkerDecoding() throws {
        let cases: [(marker: String?, expected: IdentifierMatching)] = [
            (nil, .raw),
            ("null", .raw),
            (supportedMarker, .sha256(salt: salt)),
            ("{ \"algorithm\": \"sha256\", \"salt\": \"\(salt)\", \"extra\": true }", .sha256(salt: salt)),
            ("{ \"algorithm\": \"sha512\", \"salt\": \"\(salt)\" }", .unmatchable),
            ("{ \"salt\": \"\(salt)\" }", .unmatchable),
            ("{ \"algorithm\": \"sha256\" }", .unmatchable),
            ("{ \"algorithm\": \"sha256\", \"salt\": 12345 }", .unmatchable),
            ("{ \"algorithm\": \"sha256\", \"salt\": \"\" }", .unmatchable),
            ("{ \"algorithm\": \"sha256\", \"salt\": null }", .unmatchable),
            ("{}", .unmatchable),
            ("\"sha256\"", .unmatchable),
            ("[]", .unmatchable),
            ("1", .unmatchable),
        ]

        for (marker, expected) in cases {
            let data = Data(rulesFile(marker: marker, flags: []).utf8)
            let envelope = try JSONDecoder().decode(RulesEnvelope.self, from: data)

            XCTAssertEqual(envelope.identifierMatching, expected, marker ?? "no marker")
        }
    }

    func testHashedRulesServeWhatTheRawRulesServe() async throws {
        let contexts = [
            user123,
            stranger,
            Context(type: "user", identifier: "alice@example.com"),
            Context(type: "team", identifier: "user-123"),
            Context(type: "team", identifier: "alice@example.com"),
            Context(type: "user", identifier: "Alice@example.com"),
        ]

        for context in contexts {
            let hashed = try await served(hashedFile, to: context)
            let raw = try await served(rawFile, to: context)

            XCTAssertEqual(hashed, raw, "\(context.type) \(context.identifier ?? "")")
        }

        let listed = try await served(hashedFile, to: user123)
        XCTAssertEqual(listed, matching(["ctx-equal", "ctx-in", "seg-in"]))

        let unlisted = try await served(hashedFile, to: stranger)
        XCTAssertEqual(unlisted, matching(["ctx-notequal", "ctx-notin", "seg-notin"]))
    }

    func testWithoutAnIdentifierNoHashedRuleMatches() async throws {
        let emptyDigest = try XCTUnwrap(IdentifierMatching.sha256(salt: salt).listedForm(of: ""))
        let file = rulesFile(marker: supportedMarker, flags: identifierFlags(user123: emptyDigest, alice: Digest.alice))

        for context in [nil, Context(type: "user"), Context(type: "user", identifier: "")] {
            let values = try await served(file, to: context)

            XCTAssertEqual(values, matching([]))
        }
    }

    func testAComparisonThatNeedsTheTextNeverMatchesAHashedList() async throws {
        for comparer in ["contains", "notcontains", "startswith", "notstartswith", "endswith", "notendswith", "gt", "lt"] {
            for selector in ["context", "segment"] {
                let file = rulesFile(
                    marker: supportedMarker,
                    flags: [flag("rule", selector: selector, comparer: comparer, values: [(Digest.user123, nil)])]
                )

                for context in [user123, stranger] {
                    let values = try await served(file, to: context)

                    XCTAssertEqual(values, ["rule": "fallback"], "\(selector) \(comparer)")
                }
            }
        }
    }

    func testASegmentWithoutValuesMatchesNobodyAndAnEmptyOneHasEverybodyOutside() async throws {
        let cases: [(values: String, comparer: String, expected: String)] = [
            ("", "in", "fallback"),
            ("", "notin", "fallback"),
            (", \"values\": null", "in", "fallback"),
            (", \"values\": null", "notin", "fallback"),
            (", \"values\": []", "in", "fallback"),
            (", \"values\": []", "notin", "match"),
        ]

        for (values, comparer, expected) in cases {
            let file = rulesFile(marker: supportedMarker, flags: ["""
            { "version": "1", "type": "string", "key": "rule", "name": "rule",
              "target": { "version": "1", "value": { "version": "1", "value": { "string": "fallback" } } },
              "rules": [ {
                "criteria": { "selector": "segment", "comparer": "\(comparer)"\(values) },
                "value": { "version": "1", "value": { "string": "match" } }
              } ] }
            """])

            let served = try await served(file, to: user123)

            XCTAssertEqual(served, ["rule": expected], "\(comparer) \(values)")
        }
    }

    /// Swift compares strings by canonical equivalence, which a raw file keeps relying on.
    /// Digests are of the code points as given.
    func testHashedIdentifiersAreNotNormalized() async throws {
        let precomposed = "j\u{00FC}rgen"
        let decomposed = Context(type: "user", identifier: "ju\u{0308}rgen")
        let digest = try XCTUnwrap(IdentifierMatching.sha256(salt: salt).listedForm(of: precomposed))
        let listing = { (identifier: String) in
            [flag("ctx-equal", selector: "context", comparer: "equal", values: [(identifier, nil)])]
        }

        let raw = try await served(rulesFile(marker: nil, flags: listing(precomposed)), to: decomposed)
        let hashed = try await served(rulesFile(marker: supportedMarker, flags: listing(digest)), to: decomposed)

        XCTAssertEqual(raw, ["ctx-equal": "match"])
        XCTAssertEqual(hashed, ["ctx-equal": "fallback"])
    }

    func testAnUnusableMarkerStopsIdentifierRulesOnlyAndWarnsOnce() async throws {
        let attributeRule = """
        { "version": "1", "type": "string", "key": "by-country", "name": "by-country",
          "target": { "version": "1", "value": { "version": "1", "value": { "string": "fallback" } } },
          "rules": [ {
            "criteria": { "selector": "attribute", "selector_subtype": "country", "comparer": "equal", "values": ["US"] },
            "value": { "version": "1", "value": { "string": "match" } }
          } ] }
        """
        let file = rulesFile(
            marker: "{ \"algorithm\": \"sha512\", \"salt\": \"\(salt)\" }",
            flags: identifierFlags(user123: "user-123", alice: "alice@example.com") + [attributeRule]
        )
        let context = user123.addingAttribute(Attribute("country", values: ["US"]))
        let logger = WarningLogger()

        let values = try await served(file, to: context, logger: logger)

        XCTAssertEqual(values, matching([]).merging(["by-country": "match"]) { current, _ in current })
        XCTAssertEqual(logger.warnings.count, 1)
        XCTAssertTrue(logger.warnings.first?.contains("cannot match") == true)
    }

    func testRolloutBucketsOnTheRawIdentifier() async throws {
        let rolloutSalt = "rollout-salt"
        let digestOf = { try XCTUnwrap(IdentifierMatching.sha256(salt: salt).listedForm(of: $0)) }
        // In the rollout by its identifier and out of it by its digest.
        let identifier = try XCTUnwrap((1...200).map { "rollout-user-\($0)" }.first { candidate in
            let digest = IdentifierMatching.sha256(salt: salt).listedForm(of: candidate)

            return RolloutBucketer.isInBucket(salt: rolloutSalt, contextIdentifier: candidate, percentage: 50)
                && !RolloutBucketer.isInBucket(salt: rolloutSalt, contextIdentifier: digest, percentage: 50)
        })
        let file = rulesFile(marker: supportedMarker, flags: ["""
        { "version": "1", "type": "string", "key": "rollout", "name": "rollout",
          "target": { "version": "1", "value": { "version": "1", "value": { "string": "out" } } },
          "rollout": {
            "target": { "version": "2", "value": { "version": "2", "value": { "string": "in" } } },
            "rules": [ {
              "criteria": { "selector": "context", "comparer": "equal", "values": [ { "identifier": "\(try digestOf(identifier))", "type": null } ] },
              "value": { "version": "2", "value": { "string": "listed" } }
            } ],
            "percentage": 50, "salt": "\(rolloutSalt)", "status": "active"
          } }
        """])

        let values = try await served(file, to: Context(type: "user", identifier: identifier))

        XCTAssertEqual(values, ["rollout": "listed"])
    }

    func testMarkerSurvivesTheUserDefaultsCache() async throws {
        let domain = "com.zenmanage.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let cache = UserDefaultsRuleCache(userDefaults: defaults)
        let configuration = try makeConfiguration(cache: cache)

        serveFromAPI(hashedFile)
        let fetched = try await Zenmanage(configuration: configuration).flags().withContext(user123).single("ctx-equal")
        XCTAssertEqual(fetched.asString(), "match")
        XCTAssertEqual(try fileInEntry(of: cache), hashedFile)

        URLProtocolMock.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        let cached = try await Zenmanage(configuration: configuration).flags().withContext(user123).single("ctx-equal")
        XCTAssertEqual(cached.asString(), "match")
    }

    func testUpgradeFetchesInsteadOfReadingTheUnhashedCache() async throws {
        let domain = "com.zenmanage.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let cache = UserDefaultsRuleCache(userDefaults: defaults)
        // What a release before hashed identifiers left behind. Its rules differ from the API's.
        let stale = rulesFile(
            marker: nil,
            flags: [flag("ctx-equal", selector: "context", comparer: "equal", values: [("someone-else", nil)])]
        )
        try cache.set("zenmanage_rules", value: stale, ttl: 3600)
        serveFromAPI(hashedFile)

        let flags = Zenmanage(configuration: try makeConfiguration(cache: cache)).flags()
        let flag = try await flags.withContext(user123).single("ctx-equal")

        XCTAssertEqual(flag.asString(), "match")
        XCTAssertEqual(try fileInEntry(of: cache), hashedFile)
        // An app that goes back to the older release still finds only rules it can read.
        XCTAssertEqual(try cache.get("zenmanage_rules"), stale)
    }

    func testRefreshReplacesTheMarkerWithTheFlags() async throws {
        let manager = Zenmanage(configuration: try makeConfiguration()).flags().withContext(user123)

        for file in [rawFile, hashedFile, rawFile] {
            serveFromAPI(file)
            try await manager.refreshRules()

            let flag = try await manager.single("ctx-equal")
            XCTAssertEqual(flag.asString(), "match", file)
        }
    }
}
