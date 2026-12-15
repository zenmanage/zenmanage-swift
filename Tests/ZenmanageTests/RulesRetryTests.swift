import XCTest
@testable import Zenmanage

/// A rules request is retried only when another attempt could succeed: 429, 5xx and network
/// errors get three attempts, while 401, 403 and 404 get one.
final class RulesRetryTests: XCTestCase {
    private var apiRequests = 0
    private var cdnRequests = 0

    override func setUp() {
        super.setUp()
        apiRequests = 0
        cdnRequests = 0
    }

    override func tearDown() {
        URLProtocolMock.requestHandler = nil
        super.tearDown()
    }

    /// Answers each request with the status returned for it, counting requests by destination.
    /// The closures are given the number of the request, starting at 1.
    private func respond(api: @escaping (Int) -> Int = { _ in 200 }, cdn: @escaping (Int) -> Int = { _ in 200 }) {
        URLProtocolMock.requestHandler = { [self] request in
            let url = request.url!

            if url.host == "cdn.example.com" {
                cdnRequests += 1
                return (makeHTTPResponse(url: url, statusCode: cdn(cdnRequests)), makeRulesResponseJSON())
            }

            apiRequests += 1
            return (makeHTTPResponse(url: url, statusCode: api(apiRequests)), makeMetadataResponseJSON())
        }
    }

    private func fetchRulesError() async throws -> String {
        let client = APIClient(configuration: try makeConfiguration())

        do {
            _ = try await client.getRules()
        } catch let ZenmanageError.fetchRules(message) {
            return message
        }

        XCTFail("Expected the rules fetch to fail")
        return ""
    }

    func testDoesNotRetryARejectionFromTheAPI() async throws {
        for status in [401, 403, 404] {
            apiRequests = 0
            respond(api: { _ in status })

            let message = try await fetchRulesError()

            XCTAssertEqual(apiRequests, 1, "status \(status)")
            XCTAssertEqual(cdnRequests, 0, "status \(status)")
            XCTAssertEqual(message, "Failed to fetch rules: Request failed with status \(status)")
        }
    }

    func testDoesNotRetryARejectionFromTheCDN() async throws {
        for status in [401, 403, 404] {
            apiRequests = 0
            cdnRequests = 0
            respond(cdn: { _ in status })

            _ = try await fetchRulesError()

            XCTAssertEqual(apiRequests, 1, "status \(status)")
            XCTAssertEqual(cdnRequests, 1, "status \(status)")
        }
    }

    func testMakesThreeAttemptsWhenRetryingCanHelp() async throws {
        for status in [429, 500, 503] {
            apiRequests = 0
            respond(api: { _ in status })

            let message = try await fetchRulesError()

            XCTAssertEqual(apiRequests, 3, "status \(status)")
            XCTAssertEqual(message, "Failed to fetch rules after 3 attempts: Request failed with status \(status)")
        }
    }

    func testMakesThreeAttemptsAfterANetworkError() async throws {
        URLProtocolMock.requestHandler = { [self] _ in
            apiRequests += 1
            throw URLError(.cannotConnectToHost)
        }

        _ = try await fetchRulesError()

        XCTAssertEqual(apiRequests, 3)
    }

    func testStopsAtARejectionThatFollowsATransientFailure() async throws {
        respond(api: { $0 == 1 ? 500 : 401 })

        let message = try await fetchRulesError()

        XCTAssertEqual(apiRequests, 2)
        XCTAssertEqual(message, "Failed to fetch rules: Request failed with status 401")
    }

    func testLoadsTheRulesAfterARateLimit() async throws {
        respond(api: { $0 == 1 ? 429 : 200 })

        let client = APIClient(configuration: try makeConfiguration())
        let rules = try await client.getRules().envelope

        XCTAssertEqual(rules.flags.count, 2)
        XCTAssertEqual(apiRequests, 2)
        XCTAssertEqual(cdnRequests, 1)
    }

    func testSingleServesTheDefaultAfterOneRejectedRequest() async throws {
        respond(api: { _ in 401 })
        let sdk = try Zenmanage(configuration: makeConfiguration(cache: NullRuleCache()))

        let flag = try await sdk.flags().single("new-ui", defaultValue: true)

        XCTAssertTrue(flag.isEnabled())
        XCTAssertEqual(apiRequests, 1)
    }
}
