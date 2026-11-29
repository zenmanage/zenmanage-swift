import Foundation
import XCTest
@testable import Zenmanage

/// Segment rules test whether the context is one of the segment's members.
final class SegmentRuleTests: XCTestCase {
    /// The flag JSON lists every segment member as a value.
    private let members = """
    [
      {"identifier": "a", "type": "user"},
      {"identifier": "b", "type": "user"},
      {"identifier": "c", "type": null}
    ]
    """

    private let expectations = ["equal": true, "in": true, "notequal": false, "notin": false]

    func testEveryMemberOfASegmentCounts() throws {
        for (comparer, matchesMembers) in expectations {
            for member in ["a", "b", "c"] {
                XCTAssertEqual(
                    try matches(comparer, values: members, context: .single(type: "user", identifier: member)),
                    matchesMembers,
                    "\(comparer) \(member)"
                )
            }

            XCTAssertEqual(
                try matches(comparer, values: members, context: .single(type: "user", identifier: "z")),
                !matchesMembers,
                "\(comparer) z"
            )
        }
    }

    func testAnEmptySegmentContainsNobody() throws {
        for (comparer, matchesMembers) in expectations {
            XCTAssertEqual(
                try matches(comparer, values: "[]", context: .single(type: "user", identifier: "a")),
                !matchesMembers,
                comparer
            )
        }
    }

    func testAMemberOfAnotherContextTypeIsIgnored() throws {
        let values = #"[{"identifier": "a", "type": "user"}]"#

        for (comparer, matchesMembers) in expectations {
            XCTAssertEqual(
                try matches(comparer, values: values, context: .single(type: "organization", identifier: "a")),
                !matchesMembers,
                comparer
            )
        }
    }

    func testAContextWithoutAnIdentifierNeverMatches() throws {
        for comparer in expectations.keys {
            XCTAssertFalse(try matches(comparer, values: members, context: Context(type: "user")), comparer)
        }
    }

    func testARuleWithoutAMemberListNeverMatches() throws {
        for values in ["", #", "values": null"#] {
            for comparer in expectations.keys {
                let json = #"{"selector": "segment", "comparer": "\#(comparer)"\#(values)}"#

                XCTAssertFalse(
                    try matches(json, context: .single(type: "user", identifier: "a")),
                    "\(comparer)\(values)"
                )
            }
        }
    }

    func testAContextRuleWithAnEmptyValueListNeverMatches() throws {
        for comparer in expectations.keys {
            let json = #"{"selector": "context", "comparer": "\#(comparer)", "values": []}"#

            XCTAssertFalse(try matches(json, context: .single(type: "user", identifier: "a")), comparer)
        }
    }

    private func matches(_ comparer: String, values: String, context: Context) throws -> Bool {
        let json = #"{"selector": "segment", "comparer": "\#(comparer)", "values": \#(values)}"#

        return try matches(json, context: context)
    }

    private func matches(_ json: String, context: Context) throws -> Bool {
        let condition = try JSONDecoder().decode(RuleCondition.self, from: Data(json.utf8))
        let rule = Rule(criteria: condition, value: .boolean(true))

        return RuleEngine().evaluate([rule], context: context) != nil
    }
}
