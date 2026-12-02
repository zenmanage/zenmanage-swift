import XCTest
@testable import Zenmanage

/// Covers ZEN-2299: every flag accessor follows the cross-SDK coercion table. A flag answers
/// `asString()` and `asNumber()` only for its own type (`""` and `0` otherwise), and `asBool()`
/// is `true` for every non-boolean flag, whatever value it holds.
final class CoercionTableTests: XCTestCase {
    private func makeFlag(_ type: FlagType, _ value: FlagValue) -> Flag {
        Flag(
            version: "1",
            type: type,
            key: "test-flag",
            name: "Test Flag",
            target: FlagTarget(version: "1", value: value)
        )
    }

    // MARK: - Flag accessors

    func testAsBoolIsTrueForEveryNonBooleanFlag() {
        XCTAssertTrue(makeFlag(.number, .number(0)).asBool())
        XCTAssertTrue(makeFlag(.number, .number(42)).asBool())
        XCTAssertTrue(makeFlag(.string, .string("")).asBool())
        XCTAssertTrue(makeFlag(.string, .string("0")).asBool())
        XCTAssertTrue(makeFlag(.string, .string("false")).asBool())
        XCTAssertTrue(makeFlag(.string, .string("FALSE")).asBool())
        XCTAssertTrue(makeFlag(.json, .json(["a": 1])).asBool())
    }

    func testAsBoolReturnsTheValueOfABooleanFlag() {
        XCTAssertTrue(makeFlag(.boolean, .boolean(true)).asBool())
        XCTAssertFalse(makeFlag(.boolean, .boolean(false)).asBool())
    }

    func testAsStringIsEmptyForEveryNonStringFlag() {
        XCTAssertEqual(makeFlag(.boolean, .boolean(true)).asString(), "")
        XCTAssertEqual(makeFlag(.boolean, .boolean(false)).asString(), "")
        XCTAssertEqual(makeFlag(.number, .number(42)).asString(), "")
        XCTAssertEqual(makeFlag(.number, .number(0)).asString(), "")
        XCTAssertEqual(makeFlag(.json, .json(["a": 1])).asString(), "")
    }

    func testAsStringReturnsTheValueOfAStringFlagWhateverItLooksLike() {
        XCTAssertEqual(makeFlag(.string, .string("control")).asString(), "control")
        XCTAssertEqual(makeFlag(.string, .string("false")).asString(), "false")
        XCTAssertEqual(makeFlag(.string, .string("42")).asString(), "42")
        XCTAssertEqual(makeFlag(.string, .string("")).asString(), "")
    }

    func testAsNumberIsZeroForEveryNonNumberFlag() {
        XCTAssertEqual(makeFlag(.boolean, .boolean(true)).asNumber(), 0)
        XCTAssertEqual(makeFlag(.boolean, .boolean(false)).asNumber(), 0)
        XCTAssertEqual(makeFlag(.string, .string("42")).asNumber(), 0)
        XCTAssertEqual(makeFlag(.string, .string("3.5")).asNumber(), 0)
        XCTAssertEqual(makeFlag(.json, .json([1, 2])).asNumber(), 0)
    }

    func testAsNumberReturnsTheValueOfANumberFlag() {
        XCTAssertEqual(makeFlag(.number, .number(42)).asNumber(), 42)
        XCTAssertEqual(makeFlag(.number, .number(-0.5)).asNumber(), -0.5)
        XCTAssertEqual(makeFlag(.number, .number(0)).asNumber(), 0)
    }

    func testIsEnabledIsFalseForNonBooleanFlagsEvenThoughAsBoolIsTrue() {
        XCTAssertFalse(makeFlag(.string, .string("on")).isEnabled())
        XCTAssertFalse(makeFlag(.number, .number(1)).isEnabled())
        XCTAssertFalse(makeFlag(.json, .json(["a": 1])).isEnabled())
        XCTAssertTrue(makeFlag(.boolean, .boolean(true)).isEnabled())
        XCTAssertFalse(makeFlag(.boolean, .boolean(false)).isEnabled())
    }

    // MARK: - Objective-C bridge

    func testObjectiveCBridgeFollowsTheCoercionTable() {
        let booleanFlag = ObjCFlag(flag: makeFlag(.boolean, .boolean(true)))
        XCTAssertTrue(booleanFlag.asBool())
        XCTAssertEqual(booleanFlag.asString(), "")
        XCTAssertEqual(booleanFlag.asNumber(), 0)

        let stringFlag = ObjCFlag(flag: makeFlag(.string, .string("0")))
        XCTAssertTrue(stringFlag.asBool())
        XCTAssertEqual(stringFlag.asString(), "0")
        XCTAssertEqual(stringFlag.asNumber(), 0)

        let numberFlag = ObjCFlag(flag: makeFlag(.number, .number(0)))
        XCTAssertTrue(numberFlag.asBool())
        XCTAssertEqual(numberFlag.asString(), "")
        XCTAssertEqual(numberFlag.asNumber(), 0)

        let fortyTwo = ObjCFlag(flag: makeFlag(.number, .number(42)))
        XCTAssertEqual(fortyTwo.asString(), "")
        XCTAssertEqual(fortyTwo.asNumber(), 42)
    }
}
