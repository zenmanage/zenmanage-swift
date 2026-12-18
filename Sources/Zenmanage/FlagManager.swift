import Foundation

/// The rules in memory. The flags and how their file lists identifiers are replaced
/// together, so a salt is never used with another file's flags.
final class FlagStore {
    private let lock = NSLock()
    private var rules: RulesEnvelope?

    func currentRules() -> RulesEnvelope? {
        lock.lock()
        defer { lock.unlock() }
        return rules
    }

    func setRules(_ rules: RulesEnvelope) {
        lock.lock()
        self.rules = rules
        lock.unlock()
    }

    func clear() {
        lock.lock()
        rules = nil
        lock.unlock()
    }
}

/// Fetches, caches, and evaluates flags for the current context.
public final class FlagManager {
    /// Releases before hashed identifiers cached under `zenmanage_rules`. A new key means one
    /// of them never reads hashed rules after a downgrade.
    private static let cacheKey = "zenmanage_rules_v2"

    private let apiClient: APIClient
    private let cache: any RuleCache
    private let ruleEngine: RuleEngine
    private let cacheTTL: TimeInterval
    private let logger: any ZenmanageLogger
    private let store: FlagStore
    private let context: Context
    private let defaults: DefaultsCollection

    init(
        apiClient: APIClient,
        cache: any RuleCache,
        ruleEngine: RuleEngine,
        cacheTTL: TimeInterval,
        logger: any ZenmanageLogger,
        store: FlagStore = FlagStore(),
        context: Context = Context(type: "anonymous"),
        defaults: DefaultsCollection = DefaultsCollection()
    ) {
        self.apiClient = apiClient
        self.cache = cache
        self.ruleEngine = ruleEngine
        self.cacheTTL = cacheTTL
        self.logger = logger
        self.store = store
        self.context = context
        self.defaults = defaults
    }

    /// Returns all fetched flags evaluated against the current context.
    ///
    /// Flags whose type wasn't recognized by this SDK release (e.g. a json flag served
    /// to an SDK that predates json flag support), and flags whose value for this context
    /// isn't one this release can read, are omitted rather than returned with an unusable
    /// value.
    public func all() async throws -> [Flag] {
        let rules = try await ensureRulesLoaded()
        return rules.flags
            .filter { !$0.isUnknownType }
            .compactMap { evaluateFlag($0, identifiers: rules.identifierMatching) }
    }

    /// Returns a single flag by key.
    ///
    /// A flag whose type wasn't recognized by this SDK release (e.g. a json flag served
    /// to an SDK that predates json flag support), or whose value for this context isn't
    /// one this release can read (the base value, a matched rule's value or the rollout's
    /// value), is treated the same as a flag that wasn't found: it falls back to
    /// `defaultValue`, then the `DefaultsCollection`, then throws.
    ///
    /// If loading rules fails outright (e.g. an invalid or unreachable environment token),
    /// this falls back the same way, rather than propagating the error — the caller should
    /// still get a usable value when one was provided.
    public func single(_ key: String, defaultValue: FlagValue? = nil) async throws -> Flag {
        let rules = await loadRulesOrFallBackToDefaults()

        if let rules,
           let flag = rules.flags.first(where: { $0.key == key && !$0.isUnknownType }),
           let evaluated = evaluateFlag(flag, identifiers: rules.identifierMatching)
        {
            apiClient.reportUsage(key: key, context: usageContext(), defaultValue: resolveEffectiveDefault(key: key, defaultValue: defaultValue))
            return evaluated
        }

        if let defaultValue {
            apiClient.reportUsage(key: key, context: usageContext(), defaultValue: defaultValue)
            return createFlagFromDefault(key: key, value: defaultValue)
        }

        if let defaultValue = defaults.get(key) {
            apiClient.reportUsage(key: key, context: usageContext(), defaultValue: defaultValue)
            return createFlagFromDefault(key: key, value: defaultValue)
        }

        throw ZenmanageError.evaluation("Flag not found: \(key)")
    }

    /// Convenience overload for boolean defaults.
    public func single(_ key: String, defaultValue: Bool) async throws -> Flag {
        // `FlagValue` is spelled out (rather than `.boolean(...)`) because `FlagValue` and
        // `JSONValue` both have a `.boolean` case: with the `single(_:defaultValue:)`
        // overload set including a `JSONValue` parameter, the bare shorthand is ambiguous
        // and can silently resolve to the wrong enum.
        try await single(key, defaultValue: FlagValue.boolean(defaultValue))
    }

    /// Convenience overload for string defaults.
    public func single(_ key: String, defaultValue: String) async throws -> Flag {
        try await single(key, defaultValue: FlagValue.string(defaultValue))
    }

    /// Convenience overload for integer defaults.
    public func single(_ key: String, defaultValue: Int) async throws -> Flag {
        try await single(key, defaultValue: FlagValue.number(Double(defaultValue)))
    }

    /// Convenience overload for double defaults.
    public func single(_ key: String, defaultValue: Double) async throws -> Flag {
        try await single(key, defaultValue: FlagValue.number(defaultValue))
    }

    /// Convenience overload for json defaults (a `JSONValue.object` or `JSONValue.array`,
    /// which also accept Swift dictionary/array literals directly via `ExpressibleBy...`
    /// conformance). This synthesizes a `json`-typed flag rather than coercing the default
    /// to a string.
    public func single(_ key: String, defaultValue: JSONValue) async throws -> Flag {
        try await single(key, defaultValue: FlagValue.json(defaultValue))
    }

    /// Returns a new flag manager with the supplied evaluation context.
    public func withContext(_ context: Context) -> FlagManager {
        FlagManager(
            apiClient: apiClient,
            cache: cache,
            ruleEngine: ruleEngine,
            cacheTTL: cacheTTL,
            logger: logger,
            store: store,
            context: context,
            defaults: defaults
        )
    }

    /// Returns a new flag manager with the supplied defaults collection.
    public func withDefaults(_ defaults: DefaultsCollection) -> FlagManager {
        FlagManager(
            apiClient: apiClient,
            cache: cache,
            ruleEngine: ruleEngine,
            cacheTTL: cacheTTL,
            logger: logger,
            store: store,
            context: context,
            defaults: defaults
        )
    }

    /// Reports usage for a specific flag key.
    public func reportUsage(_ key: String, context: Context? = nil, defaultValue: FlagValue? = nil) {
        apiClient.reportUsage(key: key, context: context, defaultValue: defaultValue)
    }

    /// Forces the rules cache to refresh from the network.
    public func refreshRules() async throws {
        logger.info("Refreshing rules from API", metadata: nil)
        store.clear()
        _ = try await loadRulesFromAPI()
    }

    private func usageContext() -> Context? {
        context.isAnonymousWithoutData ? nil : context
    }

    /// Resolves the default value that should be reported for usage tracking:
    /// the inline parameter if provided, otherwise a `DefaultsCollection` entry.
    private func resolveEffectiveDefault(key: String, defaultValue: FlagValue?) -> FlagValue? {
        defaultValue ?? defaults.get(key)
    }

    /// Loads the current rules, falling back to nil (so callers fall through to their own
    /// default handling) if rule-loading fails outright — e.g. an invalid or unreachable
    /// environment token.
    private func loadRulesOrFallBackToDefaults() async -> RulesEnvelope? {
        do {
            return try await ensureRulesLoaded()
        } catch {
            logger.warn("Failed to load rules, falling back to configured defaults", metadata: ["error": error.localizedDescription])
            return nil
        }
    }

    private func ensureRulesLoaded() async throws -> RulesEnvelope {
        if let rules = store.currentRules() {
            return rules
        }

        if let cachedRules = try? cache.get(Self.cacheKey), let rules = try? decodeCachedRules(cachedRules) {
            logger.debug("Loaded rules from cache", metadata: ["flag_count": "\(rules.flags.count)"])
            use(rules)
            return rules
        }

        return try await loadRulesFromAPI()
    }

    private func use(_ rules: RulesEnvelope) {
        if rules.identifierMatching == .unmatchable {
            logger.warn(
                "The rules hash identifiers in a way this SDK version cannot match, so no context or segment rule will match. Update the Zenmanage SDK.",
                metadata: nil
            )
        }

        store.setRules(rules)
    }

    private func loadRulesFromAPI() async throws -> RulesEnvelope {
        logger.info("Fetching rules from API", metadata: nil)

        let (envelope, payload) = try await apiClient.getRules()
        use(envelope)

        do {
            // Cached as it arrived, so a later release can still read what this one skipped.
            if let serialized = String(data: payload, encoding: .utf8) {
                try cache.set(Self.cacheKey, value: serialized, ttl: cacheTTL)
            }
        } catch {
            logger.warn("Failed to cache rules", metadata: ["error": error.localizedDescription])
        }

        return envelope
    }

    private func decodeCachedRules(_ serialized: String) throws -> RulesEnvelope {
        guard let data = serialized.data(using: .utf8) else {
            throw ZenmanageError.cache("Cached rules are not valid UTF-8")
        }

        let decoder = JSONDecoder()
        decoder.userInfo[.zenmanageLogger] = logger
        return try decoder.decode(RulesEnvelope.self, from: data)
    }

    /// Evaluates the flag for the current context, or returns nil when it has no value for it,
    /// so the caller treats the flag as missing: the flag has no value of its own and the context
    /// is outside its rollout, or the value that evaluation picks isn't one this SDK release can
    /// read. The value is checked after the rollout and the rules have chosen it: a readable base
    /// value doesn't save an unreadable rule value, and an unreadable base value doesn't hide a
    /// readable rule value.
    private func evaluateFlag(_ flag: Flag, identifiers: IdentifierMatching) -> Flag? {
        guard let evaluated = evaluateSelectedTarget(flag, identifiers: identifiers) else {
            return nil
        }

        if evaluated.value == .unknown {
            logger.debug("Treating a flag whose value this SDK can't read as missing", metadata: ["key": flag.key])
            return nil
        }

        return evaluated
    }

    private func evaluateSelectedTarget(_ flag: Flag, identifiers: IdentifierMatching) -> Flag? {
        let selectedTarget: FlagTarget
        let selectedRules: [Rule]

        if let rollout = flag.rollout, RolloutBucketer.isInBucket(salt: rollout.salt, contextIdentifier: context.identifier, percentage: rollout.percentage) {
            selectedTarget = rollout.target
            selectedRules = rollout.rules
        } else {
            // Nothing to serve outside the rollout, and the rules on that missing value are not evaluated.
            guard flag.hasOwnTarget else {
                return nil
            }

            selectedTarget = flag.target
            selectedRules = flag.rules
        }

        if selectedRules.isEmpty {
            return flag.with(target: selectedTarget, rules: selectedRules)
        }

        if let matchedRule = ruleEngine.evaluate(selectedRules, context: context, identifiers: identifiers) {
            let newTarget = FlagTarget(
                version: selectedTarget.version,
                expiredAt: selectedTarget.expiredAt,
                publishedAt: selectedTarget.publishedAt,
                scheduledAt: selectedTarget.scheduledAt,
                value: matchedRule.value
            )

            return flag.with(target: newTarget, rules: selectedRules)
        }

        return flag.with(target: selectedTarget, rules: selectedRules)
    }

    private func createFlagFromDefault(key: String, value: FlagValue) -> Flag {
        let type: FlagType

        switch value {
        case .boolean:
            type = .boolean
        case .string:
            type = .string
        case .number:
            type = .number
        case .json:
            type = .json
        case .unknown:
            type = .unknown
        }

        return Flag(
            version: "default",
            type: type,
            key: key,
            name: key,
            target: FlagTarget(version: "default", value: value)
        )
    }
}