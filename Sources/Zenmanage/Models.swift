import Foundation

/// The supported Zenmanage flag types.
///
/// `unknown` covers any flag type the running SDK doesn't recognize yet (for example a
/// brand-new type introduced by a future API release, served to an SDK build that
/// predates support for it). It decodes without throwing so one unrecognized flag never
/// drops the whole rules payload; flag lookup treats a flag with this type the same as a
/// flag that wasn't found at all.
public enum FlagType: String, Codable, Hashable, Sendable {
    case boolean
    case string
    case number
    case json
    case unknown

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)

        if let knownType = FlagType(rawValue: rawValue) {
            self = knownType
        } else {
            self = .unknown
            Self.logUnrecognized(rawValue, decoder: decoder)
        }
    }

    private static func logUnrecognized(_ rawValue: String, decoder: Decoder) {
        (decoder.userInfo[.zenmanageLogger] as? any ZenmanageLogger)?.warn(
            "Unrecognized flag type; treating flag as unknown so the rest of the payload keeps evaluating",
            metadata: ["type": rawValue]
        )
    }
}

/// An arbitrary JSON value, used to represent the decoded payload of a `json`-typed flag.
///
/// Swift has no built-in dynamic JSON type, so this mirrors the union of shapes a JSON
/// document can take. Decoding and encoding both go through a single-value container, so
/// a `JSONValue` round-trips through `Codable` exactly like the raw JSON it represents.
public enum JSONValue: Hashable, Sendable, Codable {
    case object([String: JSONValue])
    case array([JSONValue])
    case string(String)
    case number(Double)
    case boolean(Bool)
    case null

    /// The safe zero value used wherever a json value is expected but unavailable (a
    /// non-json flag, or a json flag whose decoded value isn't itself an object or array).
    public static let empty: JSONValue = .object([:])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            self = .null
            return
        }

        if let boolValue = try? container.decode(Bool.self) {
            self = .boolean(boolValue)
            return
        }

        if let doubleValue = try? container.decode(Double.self) {
            self = .number(doubleValue)
            return
        }

        if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
            return
        }

        if let arrayValue = try? container.decode([JSONValue].self) {
            self = .array(arrayValue)
            return
        }

        if let objectValue = try? container.decode([String: JSONValue].self) {
            self = .object(objectValue)
            return
        }

        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Unsupported JSON value"
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()

        switch self {
        case let .object(value):
            try container.encode(value)
        case let .array(value):
            try container.encode(value)
        case let .string(value):
            try container.encode(value)
        case let .number(value):
            try container.encode(value)
        case let .boolean(value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }

    /// True for the two container shapes real json flags use (`{...}` and `[...]`); false
    /// for a bare JSON scalar, which the API allows but which real flags won't normally use.
    var isContainer: Bool {
        switch self {
        case .object, .array:
            return true
        case .string, .number, .boolean, .null:
            return false
        }
    }
}

extension JSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) {
        self = .null
    }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) {
        self = .boolean(value)
    }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) {
        self = .number(Double(value))
    }
}

extension JSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) {
        self = .number(value)
    }
}

extension JSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) {
        self = .string(value)
    }
}

extension JSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: JSONValue...) {
        self = .array(elements)
    }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(uniqueKeysWithValues: elements))
    }
}

/// A typed flag value returned by Zenmanage.
///
/// `unknown` is the sentinel used when the value payload doesn't match any recognized
/// shape (for example a brand-new value wrapper introduced by a future API release,
/// served to an SDK build that predates support for it). It decodes without throwing;
/// evaluation treats a flag whose value is `unknown` the same as a missing flag and falls
/// back to the caller-supplied default.
public enum FlagValue: Hashable, Sendable, Codable {
    case boolean(Bool)
    case string(String)
    case number(Double)
    case json(JSONValue)
    case unknown

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if let boolValue = try? container.decode(Bool.self) {
            self = .boolean(boolValue)
            return
        }

        if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
            return
        }

        if let doubleValue = try? container.decode(Double.self) {
            self = .number(doubleValue)
            return
        }

        if let jsonValue = try? container.decode(JSONValue.self), jsonValue.isContainer {
            self = .json(jsonValue)
            return
        }

        self = .unknown
        (decoder.userInfo[.zenmanageLogger] as? any ZenmanageLogger)?.warn(
            "Unrecognized flag value; treating value as unknown so the rest of the payload keeps evaluating",
            metadata: nil
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()

        switch self {
        case let .boolean(value):
            try container.encode(value)
        case let .string(value):
            try container.encode(value)
        case let .number(value):
            try container.encode(value)
        case let .json(value):
            try container.encode(value)
        case .unknown:
            try container.encodeNil()
        }
    }

    /// The boolean value, following the cross-SDK coercion table: a boolean flag returns its
    /// value, every other recognized type returns `true`. Use `Flag.isEnabled()` to read a
    /// boolean flag without that fallback.
    public var boolValue: Bool {
        switch self {
        case let .boolean(value):
            return value
        case .string, .number, .json:
            return true
        case .unknown:
            return false
        }
    }

    /// The string value: a string flag returns its value, every other type returns `""`.
    public var stringValue: String {
        switch self {
        case let .string(value):
            return value
        case .boolean, .number, .json, .unknown:
            return ""
        }
    }

    /// The number value: a number flag returns its value, every other type returns `0`.
    public var numberValue: Double {
        switch self {
        case let .number(value):
            return value
        case .boolean, .string, .json, .unknown:
            return 0
        }
    }

    /// The decoded json value, following the same "only recognizes its own type, safe
    /// fallback otherwise" pattern as `boolValue`/`stringValue`/`numberValue`. A json flag
    /// whose decoded value isn't itself an object or array (a bare JSON scalar) falls back
    /// to `.empty` too, rather than wrapping the scalar.
    public var jsonValue: JSONValue {
        switch self {
        case let .json(value):
            return value.isContainer ? value : .empty
        case .boolean, .string, .number, .unknown:
            return .empty
        }
    }
}

extension FlagValue: CustomStringConvertible {
    /// A readable rendering of the value for logs and debugging. Unlike `stringValue`, which
    /// is `""` for every non-string value, this shows what the flag holds.
    public var description: String {
        switch self {
        case let .boolean(value):
            return String(value)
        case let .string(value):
            return value
        case let .number(value):
            // `Int(value)` traps outside `Int`'s range (and for infinity/NaN), so whole numbers
            // too large to be exact integers fall through to `String(value)` instead.
            if value.rounded() == value, abs(value) < 1e15 {
                return String(Int(value))
            }
            return String(value)
        case .json, .unknown:
            return ""
        }
    }
}

/// A context selector used by `context` or `segment` rules.
public struct ContextTarget: Codable, Hashable, Sendable {
    public let identifier: String
    public let type: String?

    public init(identifier: String, type: String? = nil) {
        self.identifier = identifier
        self.type = type
    }
}

/// A rule condition value, which can be either string-based or context-target-based.
public enum RuleConditionValue: Hashable, Sendable, Codable {
    case string(String)
    case strings([String])
    case contextTarget(ContextTarget)
    case contextTargets([ContextTarget])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
            return
        }

        if let stringValues = try? container.decode([String].self) {
            self = .strings(stringValues)
            return
        }

        if let target = try? container.decode(ContextTarget.self) {
            self = .contextTarget(target)
            return
        }

        if let targets = try? container.decode([ContextTarget].self) {
            self = .contextTargets(targets)
            return
        }

        throw DecodingError.typeMismatch(
            RuleConditionValue.self,
            DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unsupported rule condition value")
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()

        switch self {
        case let .string(value):
            try container.encode(value)
        case let .strings(values):
            try container.encode(values)
        case let .contextTarget(target):
            try container.encode(target)
        case let .contextTargets(targets):
            try container.encode(targets)
        }
    }

    var stringValues: [String]? {
        switch self {
        case let .string(value):
            return [value]
        case let .strings(values):
            return values
        case .contextTarget, .contextTargets:
            return nil
        }
    }

    var targets: [ContextTarget] {
        switch self {
        case let .string(value):
            return [ContextTarget(identifier: value)]
        case let .strings(values):
            return values.map { ContextTarget(identifier: $0) }
        case let .contextTarget(target):
            return [target]
        case let .contextTargets(targets):
            return targets
        }
    }
}

/// A single rule condition.
public struct RuleCondition: Codable, Hashable, Sendable {
    public let attribute: String
    public let comparison: String
    public let value: RuleConditionValue?

    public init(attribute: String, comparison: String, value: RuleConditionValue? = nil) {
        self.attribute = attribute
        self.comparison = comparison
        self.value = value
    }

    // CodingKeys covers both legacy format (attribute/operator/value) and CDN format
    // (selector/selector_subtype/comparer/values). The custom decoder below handles both.
    private enum CodingKeys: String, CodingKey {
        case attribute
        case comparison = "operator"
        case value
        case selector
        case selectorSubtype = "selector_subtype"
        case comparer
        case values
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        if let selector = try container.decodeIfPresent(String.self, forKey: .selector) {
            // CDN format: selector / selector_subtype / comparer / values
            let selectorSubtype = try container.decodeIfPresent(String.self, forKey: .selectorSubtype)
            attribute = (selector == "attribute") ? (selectorSubtype ?? selector) : selector
            comparison = try container.decode(String.self, forKey: .comparer)
            value = try container.decodeIfPresent(RuleConditionValue.self, forKey: .values)
        } else {
            // Legacy format: attribute / operator / value
            attribute = try container.decode(String.self, forKey: .attribute)
            comparison = try container.decode(String.self, forKey: .comparison)
            value = try container.decodeIfPresent(RuleConditionValue.self, forKey: .value)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(attribute, forKey: .attribute)
        try container.encode(comparison, forKey: .comparison)
        try container.encodeIfPresent(value, forKey: .value)
    }
}

/// A rule target that overrides the base flag value when matched.
public struct Rule: Codable, Hashable, Sendable {
    public let version: String?
    public let description: String?
    public let criteria: RuleCondition?
    public let clauses: [RuleCondition]
    public let position: Int?
    public let value: FlagValue

    public init(
        version: String? = nil,
        description: String? = nil,
        criteria: RuleCondition? = nil,
        clauses: [RuleCondition] = [],
        position: Int? = nil,
        value: FlagValue
    ) {
        self.version = version
        self.description = description
        self.criteria = criteria
        self.clauses = clauses
        self.position = position
        self.value = value
    }

    enum CodingKeys: String, CodingKey {
        case version
        case description
        case criteria
        case clauses
        case position
        case value
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(String.self, forKey: .version)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        criteria = try container.decodeIfPresent(RuleCondition.self, forKey: .criteria)
        clauses = try container.decodeIfPresent([RuleCondition].self, forKey: .clauses) ?? []
        position = try container.decodeIfPresent(Int.self, forKey: .position)

        if let wrapper = try? container.decode(APIRuleValue.self, forKey: .value) {
            value = wrapper.value.flagValue
        } else {
            value = try container.decode(FlagValue.self, forKey: .value)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(version, forKey: .version)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encodeIfPresent(criteria, forKey: .criteria)
        if !clauses.isEmpty {
            try container.encode(clauses, forKey: .clauses)
        }
        try container.encodeIfPresent(position, forKey: .position)
        try container.encode(value, forKey: .value)
    }
}

/// The effective target value for a flag.
public struct FlagTarget: Codable, Hashable, Sendable {
    public let version: String?
    public let expiredAt: String?
    public let publishedAt: String?
    public let scheduledAt: String?
    public let value: FlagValue

    public init(
        version: String? = nil,
        expiredAt: String? = nil,
        publishedAt: String? = nil,
        scheduledAt: String? = nil,
        value: FlagValue
    ) {
        self.version = version
        self.expiredAt = expiredAt
        self.publishedAt = publishedAt
        self.scheduledAt = scheduledAt
        self.value = value
    }

    enum CodingKeys: String, CodingKey {
        case version
        case expiredAt = "expired_at"
        case publishedAt = "published_at"
        case scheduledAt = "scheduled_at"
        case value
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(String.self, forKey: .version)
        expiredAt = try container.decodeIfPresent(String.self, forKey: .expiredAt)
        publishedAt = try container.decodeIfPresent(String.self, forKey: .publishedAt)
        scheduledAt = try container.decodeIfPresent(String.self, forKey: .scheduledAt)

        if let wrapper = try? container.decode(APIRuleValue.self, forKey: .value) {
            value = wrapper.value.flagValue
        } else {
            value = try container.decode(FlagValue.self, forKey: .value)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(version, forKey: .version)
        try container.encodeIfPresent(expiredAt, forKey: .expiredAt)
        try container.encodeIfPresent(publishedAt, forKey: .publishedAt)
        try container.encodeIfPresent(scheduledAt, forKey: .scheduledAt)
        try container.encode(value, forKey: .value)
    }
}

extension JSONValue {
    /// Whether the raw `target` of a flag holds nothing at all: it is absent, `null`, `[]` or
    /// `{}`, or its value is. That is not the same as a value this release can't read, such as
    /// `{"duration": "PT5S"}`. A bare `{}` or `[]` as the value of a json flag is an empty json
    /// value, which is something.
    static func holdsNothing(target: JSONValue?, isJSONFlag: Bool) -> Bool {
        guard let target, case .object(let fields) = target else {
            return target.map { $0.isEmptyOrNull } ?? true
        }

        guard let value = fields["value"] else {
            return true
        }

        if value.isEmptyOrNull {
            return !(isJSONFlag && value != .null)
        }

        guard case .object(let wrapper) = value else {
            return false
        }

        // `{"version": ..., "value": ...}`: a wrapper with no `value` of its own, or an empty one.
        if let inner = wrapper["value"] {
            return inner.isEmptyOrNull
        }

        return wrapper.keys.allSatisfy { $0 == "version" }
    }

    private var isEmptyOrNull: Bool {
        switch self {
        case .null: true
        case .array(let items): items.isEmpty
        case .object(let fields): fields.isEmpty
        default: false
        }
    }
}

/// Percentage rollout data returned by the API.
public struct Rollout: Codable, Hashable, Sendable {
    public let target: FlagTarget
    public let rules: [Rule]
    public let percentage: Double
    public let salt: String
    public let status: String

    public init(target: FlagTarget, rules: [Rule], percentage: Double, salt: String, status: String) {
        self.target = target
        self.rules = rules
        self.percentage = percentage
        self.salt = salt
        self.status = status
    }
}

/// A single feature flag with its metadata and evaluation helpers.
public struct Flag: Codable, Hashable, Sendable {
    public let version: String
    public let type: FlagType
    public let key: String
    public let name: String
    public let target: FlagTarget
    public let rules: [Rule]
    public let rollout: Rollout?

    /// False for a flag with no value of its own, whose only published value is in its rollout:
    /// `target` is then an unreadable placeholder, it is never served, and the rules on it are
    /// not evaluated. A context outside the rollout is served no value, so the flag is missing.
    let hasOwnTarget: Bool

    public init(
        version: String,
        type: FlagType,
        key: String,
        name: String,
        target: FlagTarget,
        rules: [Rule] = [],
        rollout: Rollout? = nil
    ) {
        self.version = version
        self.type = type
        self.key = key
        self.name = name
        self.target = target
        self.rules = rules
        self.rollout = rollout
        hasOwnTarget = true
    }

    enum CodingKeys: String, CodingKey {
        case version
        case type
        case key
        case name
        case target
        case rules
        case rollout
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(String.self, forKey: .version)
        type = try container.decode(FlagType.self, forKey: .type)
        key = try container.decode(String.self, forKey: .key)
        name = try container.decode(String.self, forKey: .name)
        rules = try container.decodeIfPresent([Rule].self, forKey: .rules) ?? []

        // A rollout with no value of its own is ignored, rules and all, and the flag's own value is
        // served as it would be with no rollout. One that holds something this release can't read is
        // kept: a context it serves is served the flag as missing.
        let rawRollout = try container.decodeIfPresent(JSONValue.self, forKey: .rollout)

        if case .object(let fields)? = rawRollout,
           JSONValue.holdsNothing(target: fields["target"], isJSONFlag: type == .json) {
            rollout = nil
        } else {
            rollout = try container.decodeIfPresent(Rollout.self, forKey: .rollout)
        }

        // A target with nothing in it (`[]`, `null`, `{}`, no value, an empty value) next to a rollout
        // is the state of a flag whose only published value is rolling out. Only the rollout can
        // serve it, so the flag is kept. Without a rollout nothing changes: a target that fails to
        // decode drops the flag, and one that holds something this release can't read is kept as it
        // is, so a rule can still serve over it.
        let rawTarget = try container.decodeIfPresent(JSONValue.self, forKey: .target)

        if rollout != nil, JSONValue.holdsNothing(target: rawTarget, isJSONFlag: type == .json) {
            target = FlagTarget(value: .unknown)
            hasOwnTarget = false
        } else {
            target = try container.decode(FlagTarget.self, forKey: .target)
            hasOwnTarget = true
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(type, forKey: .type)
        try container.encode(key, forKey: .key)
        try container.encode(name, forKey: .name)
        if hasOwnTarget {
            try container.encode(target, forKey: .target)
        } else {
            try container.encode([JSONValue](), forKey: .target)
        }
        if !rules.isEmpty {
            try container.encode(rules, forKey: .rules)
        }
        try container.encodeIfPresent(rollout, forKey: .rollout)
    }

    public var value: FlagValue {
        target.value
    }

    /// True when this flag's type wasn't recognized by this SDK release (for example a
    /// json flag served to an SDK that predates json flag support). Flag lookup treats
    /// such a flag the same as one that wasn't found, falling back to the caller's default.
    var isUnknownType: Bool {
        type == .unknown
    }

    public func isEnabled() -> Bool {
        guard type == .boolean else {
            return false
        }

        return value.boolValue
    }

    public func asBool() -> Bool {
        value.boolValue
    }

    public func asString() -> String {
        value.stringValue
    }

    public func asNumber() -> Double {
        value.numberValue
    }

    public func asJson() -> JSONValue {
        value.jsonValue
    }

    func with(target: FlagTarget, rules: [Rule]) -> Flag {
        Flag(version: version, type: type, key: key, name: name, target: target, rules: rules)
    }
}

/// A multi-value context attribute used for client-side rule evaluation.
public struct Attribute: Codable, Hashable, Sendable {
    public let key: String
    public private(set) var values: [String]

    public init(_ key: String, values: [String] = []) {
        self.key = key
        self.values = values
    }

    public mutating func addValue(_ value: String) {
        values.append(value)
    }

    enum CodingKeys: String, CodingKey {
        case key
        case values
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(String.self, forKey: .key)

        let nestedValues = try container.decode([AttributeValuePayload].self, forKey: .values)
        values = nestedValues.map(\.value)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key, forKey: .key)
        try container.encode(values.map(AttributeValuePayload.init), forKey: .values)
    }
}

/// The evaluation context for rules and usage reporting.
public struct Context: Codable, Hashable, Sendable {
    public let type: String
    public let name: String?
    public let identifier: String?
    public private(set) var attributes: [Attribute]

    public init(type: String, name: String? = nil, identifier: String? = nil, attributes: [Attribute] = []) {
        self.type = type
        self.name = name
        self.identifier = identifier
        self.attributes = attributes
    }

    public static func single(type: String, identifier: String, name: String? = nil) -> Context {
        Context(type: type, name: name, identifier: identifier)
    }

    public func attribute(forKey key: String) -> Attribute? {
        attributes.first(where: { $0.key == key })
    }

    public func hasAttribute(_ key: String) -> Bool {
        attribute(forKey: key) != nil
    }

    public func addingAttribute(_ attribute: Attribute) -> Context {
        var copy = self
        copy.attributes.removeAll(where: { $0.key == attribute.key })
        copy.attributes.append(attribute)
        return copy
    }

    var isAnonymousWithoutData: Bool {
        type == "anonymous" && name == nil && identifier == nil && attributes.isEmpty
    }
}

/// Mutable defaults used when a flag is missing from the fetched rules.
public final class DefaultsCollection {
    private var storage: [String: FlagValue]

    public init(_ storage: [String: FlagValue] = [:]) {
        self.storage = storage
    }

    public static func fromDictionary(_ values: [String: FlagValue]) -> DefaultsCollection {
        DefaultsCollection(values)
    }

    @discardableResult
    public func set(_ key: String, value: FlagValue) -> DefaultsCollection {
        storage[key] = value
        return self
    }

    @discardableResult
    public func set(_ key: String, bool value: Bool) -> DefaultsCollection {
        set(key, value: .boolean(value))
    }

    @discardableResult
    public func set(_ key: String, string value: String) -> DefaultsCollection {
        set(key, value: .string(value))
    }

    @discardableResult
    public func set(_ key: String, number value: Double) -> DefaultsCollection {
        set(key, value: .number(value))
    }

    @discardableResult
    public func set(_ key: String, int value: Int) -> DefaultsCollection {
        set(key, value: .number(Double(value)))
    }

    @discardableResult
    public func set(_ key: String, json value: JSONValue) -> DefaultsCollection {
        set(key, value: .json(value))
    }

    public func get(_ key: String) -> FlagValue? {
        storage[key]
    }

    public func has(_ key: String) -> Bool {
        storage[key] != nil
    }

    public func delete(_ key: String) {
        storage.removeValue(forKey: key)
    }

    public func clear() {
        storage.removeAll()
    }

    public func size() -> Int {
        storage.count
    }

    public func keys() -> [String] {
        storage.keys.sorted()
    }
}

struct RulesEnvelope: Decodable {
    let version: String
    let flags: [Flag]
    /// Belongs to `flags`: a salt is only ever used with the file it came in.
    let identifierMatching: IdentifierMatching

    private enum CodingKeys: String, CodingKey {
        case version
        case flags
        case identifierHash = "identifier_hash"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(String.self, forKey: .version)
        flags = try container.decode([SkippableFlag].self, forKey: .flags).compactMap(\.flag)
        identifierMatching = try container.decodeIfPresent(IdentifierMatching.self, forKey: .identifierHash) ?? .raw
    }
}

/// One entry of `flags` in the rules file. Decoding it never throws, so a flag this SDK can't
/// read (no `type`, no `target`, a `target` of `[]`) is left out and treated the same as a
/// flag that wasn't found, instead of failing the whole file.
private struct SkippableFlag: Decodable {
    let flag: Flag?

    private enum CodingKeys: String, CodingKey {
        case key
    }

    init(from decoder: Decoder) {
        do {
            flag = try Flag(from: decoder)
        } catch {
            flag = nil

            let container = try? decoder.container(keyedBy: CodingKeys.self)
            let key = try? container?.decode(String.self, forKey: .key)
            (decoder.userInfo[.zenmanageLogger] as? any ZenmanageLogger)?.warn(
                "Skipping a flag that couldn't be read; the rest of the rules keep evaluating",
                metadata: ["key": key ?? "unknown"]
            )
        }
    }
}

private struct AttributeValuePayload: Codable {
    let value: String

    init(_ value: String) {
        self.value = value
    }
}

private struct APIRuleValue: Codable {
    let version: String?
    let value: APITypedValue
}

private struct APITypedValue: Codable {
    let boolean: Bool?
    let string: String?
    let number: Double?
    let json: JSONValue?

    private enum CodingKeys: String, CodingKey {
        case boolean
        case string
        case number
        case json
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        boolean = try container.decodeIfPresent(Bool.self, forKey: .boolean)
        string = try container.decodeIfPresent(String.self, forKey: .string)
        number = try container.decodeIfPresent(Double.self, forKey: .number)
        json = try container.decodeIfPresent(JSONValue.self, forKey: .json)

        // If none of the recognized keys were present (e.g. a brand-new value wrapper
        // introduced by a future API release), `flagValue` below falls back to `.unknown`.
        // Unknown keys are otherwise ignored by keyed decoding, so this is the only signal
        // we get that the wrapper didn't match a known flag value shape. This isn't logged
        // here to avoid double-logging: an unrecognized value wrapper always accompanies
        // an unrecognized `FlagType`, whose own `init(from:)` already logs it once.
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(boolean, forKey: .boolean)
        try container.encodeIfPresent(string, forKey: .string)
        try container.encodeIfPresent(number, forKey: .number)
        try container.encodeIfPresent(json, forKey: .json)
    }

    var flagValue: FlagValue {
        if let boolean {
            return .boolean(boolean)
        }

        if let string {
            return .string(string)
        }

        if let number {
            return .number(number)
        }

        if let json {
            return .json(json)
        }

        return .unknown
    }
}