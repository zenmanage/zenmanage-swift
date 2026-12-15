import XCTest
@testable import Zenmanage

final class RolloutTests: XCTestCase {
    func testCRC32BMatchesKnownValue() {
        XCTAssertEqual(RolloutBucketer.crc32b("abc"), 0x352441C2)
    }

    func testRolloutBucketingIsDeterministicAndMonotonic() {
        let userID = "user-rollout-1"
        let salt = "rollout-salt"

        let tenPercent = RolloutBucketer.isInBucket(salt: salt, contextIdentifier: userID, percentage: 10)
        let fiftyPercent = RolloutBucketer.isInBucket(salt: salt, contextIdentifier: userID, percentage: 50)
        let hundredPercent = RolloutBucketer.isInBucket(salt: salt, contextIdentifier: userID, percentage: 100)

        XCTAssertEqual(tenPercent, RolloutBucketer.isInBucket(salt: salt, contextIdentifier: userID, percentage: 10))
        XCTAssertTrue(!tenPercent || fiftyPercent)
        XCTAssertTrue(hundredPercent)
    }
}