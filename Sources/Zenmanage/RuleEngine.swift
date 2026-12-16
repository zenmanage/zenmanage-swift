import Foundation

struct RolloutBucketer {
    private static let table: [UInt32] = (0..<256).map { index in
        var crc = UInt32(index)

        for _ in 0..<8 {
            if crc & 1 == 1 {
                crc = (crc >> 1) ^ 0xEDB88320
            } else {
                crc = crc >> 1
            }
        }

        return crc
    }

    static func crc32b(_ input: String) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF

        for byte in input.utf8 {
            let lookupIndex = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = (crc >> 8) ^ table[lookupIndex]
        }

        return crc ^ 0xFFFF_FFFF
    }

    /// A percentage outside 0 to 100 needs no special case: buckets run from 0 to 99, so
    /// below 0 includes nobody and above 100 includes everyone with an identifier.
    static func isInBucket(salt: String, contextIdentifier: String?, percentage: Double) -> Bool {
        guard let contextIdentifier, !contextIdentifier.isEmpty else {
            return false
        }

        let hash = crc32b("\(salt):\(contextIdentifier)")
        let bucket = Double(hash % 100)
        return bucket < percentage
    }
}

final class RuleEngine {
    /// The comparisons that test whether a context is listed in a `context` or `segment`
    /// rule, each with whether it matches the listed contexts (`true`) or everyone else
    /// (`false`).
    private static let membershipComparisons = ["equal": true, "in": true, "notequal": false, "notin": false]

    /// Returns the first rule that matches the context, lowest `position` first.
    ///
    /// The rules payload isn't guaranteed to arrive in `position` order, so the engine
    /// orders them itself, the same as the PHP, Ruby, and Flutter SDKs. Rules without a
    /// `position` count as `0`, and rules that share a position keep their payload order.
    ///
    /// `identifiers` says how the rules file the rules came from lists identifiers.
    func evaluate(_ rules: [Rule], context: Context, identifiers: IdentifierMatching = .raw) -> Rule? {
        for rule in Self.ordered(rules) {
            if evaluate(rule, context: context, identifiers: identifiers) {
                return rule
            }
        }

        return nil
    }

    static func ordered(_ rules: [Rule]) -> [Rule] {
        guard rules.count > 1, rules.contains(where: { $0.position != nil }) else {
            return rules
        }

        return rules.enumerated()
            .sorted { lhs, rhs in
                let lhsPosition = lhs.element.position ?? 0
                let rhsPosition = rhs.element.position ?? 0

                return lhsPosition == rhsPosition ? lhs.offset < rhs.offset : lhsPosition < rhsPosition
            }
            .map(\.element)
    }

    private func evaluate(_ rule: Rule, context: Context, identifiers: IdentifierMatching) -> Bool {
        if !rule.clauses.isEmpty {
            return rule.clauses.allSatisfy { evaluate($0, context: context, identifiers: identifiers) }
        }

        if let criteria = rule.criteria {
            return evaluate(criteria, context: context, identifiers: identifiers)
        }

        return true
    }

    private func evaluate(_ clause: RuleCondition, context: Context, identifiers: IdentifierMatching) -> Bool {
        if clause.attribute == "context" || clause.attribute == "segment" {
            return evaluateContextClause(clause, context: context, identifiers: identifiers)
        }

        guard let attribute = context.attribute(forKey: clause.attribute) else {
            switch clause.comparison {
            case "isnull", "notequal", "notin", "notcontains", "notstartswith", "notendswith":
                return true
            default:
                return false
            }
        }

        if clause.comparison == "isnull" {
            return attribute.values.allSatisfy { $0.isEmpty }
        }
        if clause.comparison == "notnull" {
            return attribute.values.contains { !$0.isEmpty }
        }

        guard let targets = clause.value?.stringValues else {
            return false
        }

        return evaluate(values: attribute.values, comparison: clause.comparison, targets: targets)
    }

    private func evaluateContextClause(
        _ clause: RuleCondition,
        context: Context,
        identifiers: IdentifierMatching
    ) -> Bool {
        // Whether there is an identifier is decided on the raw one. Without one, or when the
        // file's identifiers can't be matched, no rule on them matches, negated or not.
        guard
            let rawIdentifier = context.identifier, !rawIdentifier.isEmpty,
            let identifier = identifiers.listedForm(of: rawIdentifier),
            let targets = clause.value?.targets
        else {
            return false
        }

        let applicableTargets = targets
            .filter { $0.type == nil || $0.type == context.type }
            .map(\.identifier)
        let matchesListed = Self.membershipComparisons[clause.comparison]

        // A digest only says whether two identifiers are the same, so no other comparison
        // means anything against a hashed list.
        if identifiers != .raw, matchesListed == nil {
            return false
        }

        // A segment's values are its member list, so every one of them counts. An empty list
        // is an empty segment, which leaves everyone outside it. A missing list isn't one.
        if clause.attribute == "segment", let matchesListed {
            return applicableTargets.contains(identifier) == matchesListed
        }

        // A context rule without targets matches nothing, negated or not.
        guard !targets.isEmpty else {
            return false
        }

        // With no target for this context's type, the context isn't listed, so only
        // `notequal` and `notin` match.
        guard !applicableTargets.isEmpty else {
            return matchesListed == false
        }

        return evaluate(values: [identifier], comparison: clause.comparison, targets: applicableTargets)
    }

    private func evaluate(values: [String], comparison: String, targets: [String]) -> Bool {
        guard let target = targets.first, !targets.isEmpty else {
            return false
        }

        switch comparison {
        case "equal":
            return values.contains(target)
        case "notequal":
            return !values.contains(target)
        case "contains":
            return values.contains(where: { $0.contains(target) })
        case "notcontains":
            return !values.contains(where: { $0.contains(target) })
        case "in":
            return values.contains(where: { targets.contains($0) })
        case "notin":
            return !values.contains(where: { targets.contains($0) })
        case "startswith":
            return values.contains(where: { $0.hasPrefix(target) })
        case "notstartswith":
            return !values.contains(where: { $0.hasPrefix(target) })
        case "endswith":
            return values.contains(where: { $0.hasSuffix(target) })
        case "notendswith":
            return !values.contains(where: { $0.hasSuffix(target) })
        case "gt":
            return compareNumbers(values: values, target: target, comparator: >)
        case "gte":
            return compareNumbers(values: values, target: target, comparator: >=)
        case "lt":
            return compareNumbers(values: values, target: target, comparator: <)
        case "lte":
            return compareNumbers(values: values, target: target, comparator: <=)
        default:
            return false
        }
    }

    private func compareNumbers(
        values: [String],
        target: String,
        comparator: (Double, Double) -> Bool
    ) -> Bool {
        guard let targetNumber = Double(target) else {
            return false
        }

        return values.contains { value in
            guard let number = Double(value) else {
                return false
            }

            return comparator(number, targetNumber)
        }
    }
}