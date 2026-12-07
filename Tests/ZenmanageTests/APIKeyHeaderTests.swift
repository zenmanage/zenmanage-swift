import XCTest
@testable import Zenmanage

/// The environment key authenticates calls to the API. The rules file on the CDN is public to
/// whoever has its URL, so that download carries no key.
final class APIKeyHeaderTests: XCTestCase {
    private var observed: [URLRequest] = []
    private let lock = NSLock()

    override func setUp() {
        super.setUp()
        observed = []
    }

    override func tearDown() {
        URLProtocolMock.requestHandler = nil
        URLProtocolMock.requestObserver = nil
        super.tearDown()
    }

    private func requests(matching predicate: (URL) -> Bool) -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return observed.filter { $0.url.map(predicate) ?? false }
    }

    func testSendsTheAPIKeyToTheAPIAndNotToTheCDN() async throws {
        let usageSent = expectation(description: "usage report sent")

        URLProtocolMock.requestObserver = { [self] request in
            lock.lock()
            observed.append(request)
            lock.unlock()

            if request.url?.path.hasSuffix("/usage") == true {
                usageSent.fulfill()
            }
        }

        URLProtocolMock.requestHandler = { request in
            if request.url?.path == "/v1/flag-json" {
                return (makeHTTPResponse(url: request.url!), makeMetadataResponseJSON())
            }

            if request.url?.host == "cdn.example.com" {
                return (makeHTTPResponse(url: request.url!), makeRulesResponseJSON())
            }

            return (makeHTTPResponse(url: request.url!), Data())
        }

        let sdk = try Zenmanage(
            configuration: makeConfiguration(cache: NullRuleCache(), enableUsageReporting: true)
        )

        _ = try await sdk.flags().single("new-ui", defaultValue: false)
        await fulfillment(of: [usageSent], timeout: 5)

        let metadata = requests { $0.path == "/v1/flag-json" }
        let rules = requests { $0.host == "cdn.example.com" }
        let usage = requests { $0.path.hasSuffix("/usage") }

        XCTAssertFalse(metadata.isEmpty)
        XCTAssertFalse(rules.isEmpty)
        XCTAssertFalse(usage.isEmpty)

        let clientAgent = "zenmanage-swift/\(ZenmanageSDK.version)"

        for request in metadata + usage {
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-ZEN-API-KEY"), "mob_test_key")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-ZEN-CLIENT-AGENT"), clientAgent)
        }

        for request in rules {
            XCTAssertNil(request.value(forHTTPHeaderField: "X-ZEN-API-KEY"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-ZEN-CLIENT-AGENT"), clientAgent)
        }
    }
}
