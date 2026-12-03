import Foundation
import XCTest
@testable import Zenmanage

/// A negated comparer is the opposite of its positive form whenever there is something to
/// compare.
final class NegatedRuleTests: XCTestCase {
    private let alice = #"[{"identifier": "alice", "type": "user"}]"#
    private let positive = ["equal", "in"]
    private let negated = ["notequal", "notin"]

    // MARK: - Attribute rules

    func testAnAttributeWithSeveralValuesIsMatchedByAnyOfThem() throws {
        let context = Context(
            type: "user",
            identifier: "alice",
            attributes: [Attribute("groups", values: ["staff", "beta"])]
        )
        let expectations: [(comparer: String, values: [String], matches: Bool)] = [
            ("in", ["staff"], true),
            ("notin", ["staff"], false),
            ("notin", ["ops"], true),
            ("notin", ["ops", "beta"], false),
            ("equal", ["staff"], true),
            ("equal", ["beta"], true),
            ("notequal", ["beta"], false),
            ("notequal", ["ops"], true),
            ("contains", ["bet"], true),
            ("notcontains", ["bet"], false),
            ("startswith", ["bet"], true),
            ("notstartswith", ["bet"], false),
            ("endswith", ["eta"], true),
            ("notendswith", ["eta"], false),
        ]

        for expectation in expectations {
            XCTAssertEqual(
                try matchesAttribute(expectation.comparer, values: expectation.values, context: context),
                expectation.matches,
                "\(expectation.comparer) \(expectation.values)"
            )
        }
    }

    func testAMissingOrEmptyAttributeMatchesOnlyNegatedComparers() throws {
        let contexts = [
            Context(type: "user", identifier: "alice"),
            Context(type: "user", identifier: "alice", attributes: [Attribute("groups")]),
        ]
        let expectations = [
            "equal": false, "in": false, "contains": false, "startswith": false, "endswith": false,
            "notequal": true, "notin": true, "notcontains": true, "notstartswith": true, "notendswith": true,
            "isnull": true, "notnull": false,
        ]

        for context in contexts {
            for (comparer, expected) in expectations {
                XCTAssertEqual(
                    try matchesAttribute(comparer, values: ["staff"], context: context),
                    expected,
                    "\(comparer) \(context.attributes)"
                )
            }
        }
    }

    // MARK: - Context rules

    func testAContextRuleComparesTheTargetsOfTheContextType() throws {
        let contexts: [(context: Context, isListed: Bool)] = [
            (.single(type: "user", identifier: "alice"), true),
            (.single(type: "user", identifier: "bob"), false),
            (.single(type: "organization", identifier: "acme"), false),
            (.single(type: "organization", identifier: "alice"), false),
        ]

        for (context, isListed) in contexts {
            for comparer in positive {
                XCTAssertEqual(
                    try matches("context", comparer, values: alice, context: context),
                    isListed,
                    "\(comparer) \(context.type) \(context.identifier ?? "nil")"
                )
            }

            for comparer in negated {
                XCTAssertEqual(
                    try matches("context", comparer, values: alice, context: context),
                    !isListed,
                    "\(comparer) \(context.type) \(context.identifier ?? "nil")"
                )
            }
        }
    }

    func testAnUntypedTargetAppliesToEveryContextType() throws {
        let values = #"[{"identifier": "alice"}]"#
        let context = Context.single(type: "organization", identifier: "alice")

        for comparer in positive {
            XCTAssertTrue(try matches("context", comparer, values: values, context: context), comparer)
        }
        for comparer in negated {
            XCTAssertFalse(try matches("context", comparer, values: values, context: context), comparer)
        }
    }

    func testNotInNeverMatchesAListedContext() throws {
        let values = #"[{"identifier": "alice", "type": "user"}, {"identifier": "bob", "type": "user"}]"#

        for identifier in ["alice", "bob"] {
            let context = Context.single(type: "user", identifier: identifier)

            XCTAssertTrue(try matches("context", "in", values: values, context: context), identifier)
            XCTAssertFalse(try matches("context", "notin", values: values, context: context), identifier)
        }
    }

    func testNotEqualIsTheOppositeOfEqualWithSeveralTargets() throws {
        let values = #"[{"identifier": "alice", "type": "user"}, {"identifier": "bob", "type": "user"}]"#

        for identifier in ["alice", "bob", "carol"] {
            let context = Context.single(type: "user", identifier: identifier)

            XCTAssertNotEqual(
                try matches("context", "equal", values: values, context: context),
                try matches("context", "notequal", values: values, context: context),
                identifier
            )
        }
    }

    func testOtherComparersDoNotMatchWithoutATargetOfTheContextType() throws {
        let context = Context.single(type: "organization", identifier: "acme")

        for comparer in ["contains", "notcontains", "startswith", "notstartswith", "endswith", "notendswith"] {
            XCTAssertFalse(try matches("context", comparer, values: alice, context: context), comparer)
        }
    }

    func testAContextWithoutAnIdentifierMatchesNoContextOrSegmentRule() throws {
        let contexts = [Context(type: "user"), Context(type: "user", identifier: "")]
        let targetLists = [
            alice,
            #"[{"identifier": "alice", "type": "organization"}]"#,
            #"[{"identifier": ""}]"#,
            "[]",
        ]
        let comparers = positive + negated + ["contains", "notcontains", "notstartswith", "notendswith"]

        for context in contexts {
            for selector in ["context", "segment"] {
                for values in targetLists {
                    for comparer in comparers {
                        XCTAssertFalse(
                            try matches(selector, comparer, values: values, context: context),
                            "\(selector) \(comparer) \(values) \(context.identifier ?? "nil")"
                        )
                    }
                }
            }
        }
    }

    func testAContextRuleWithoutTargetsMatchesNothing() throws {
        let contexts: [Context] = [
            .single(type: "user", identifier: "alice"),
            .single(type: "organization", identifier: "acme"),
        ]
        let comparers = positive + negated + ["contains", "notcontains", "notstartswith", "notendswith"]

        for context in contexts {
            for values in [#", "values": []"#, #", "values": null"#, ""] {
                for comparer in comparers {
                    let json = #"{"selector": "context", "comparer": "\#(comparer)"\#(values)}"#

                    XCTAssertFalse(try matches(json, context: context), "\(comparer)\(values) \(context.type)")
                }
            }
        }
    }

    private func matchesAttribute(_ comparer: String, values: [String], context: Context) throws -> Bool {
        let list = String(decoding: try JSONEncoder().encode(values), as: UTF8.self)
        let json = #"{"selector": "attribute", "selector_subtype": "groups", "comparer": "\#(comparer)", "values": \#(list)}"#

        return try matches(json, context: context)
    }

    private func matches(_ selector: String, _ comparer: String, values: String, context: Context) throws -> Bool {
        try matches(#"{"selector": "\#(selector)", "comparer": "\#(comparer)", "values": \#(values)}"#, context: context)
    }

    private func matches(_ json: String, context: Context) throws -> Bool {
        let condition = try JSONDecoder().decode(RuleCondition.self, from: Data(json.utf8))
        let rule = Rule(criteria: condition, value: .boolean(true))

        return RuleEngine().evaluate([rule], context: context) != nil
    }
}
