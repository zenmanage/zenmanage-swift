import Foundation

/// Fetches, caches, and evaluates flags for the current context.
///
/// The first evaluation loads the rules, and the first one after the cache TTL loads them again. A manager and every copy
/// made from it with `withContext(_:)` or `withDefaults(_:)` share the rules, one load at a time, and the wait of 30
/// seconds (or the cache TTL if that is shorter) after a load that failed.
public final class FlagManager {
    private let apiClient: APIClient
    private let ruleEngine: RuleEngine
    private let logger: any ZenmanageLogger
    private let ruleStore: RuleStore
    private let context: Context
    private let defaults: DefaultsCollection

    init(
        apiClient: APIClient,
        ruleEngine: RuleEngine,
        logger: any ZenmanageLogger,
        ruleStore: RuleStore,
        context: Context = Context(type: "anonymous"),
        defaults: DefaultsCollection = DefaultsCollection()
    ) {
        self.apiClient = apiClient
        self.ruleEngine = ruleEngine
        self.logger = logger
        self.ruleStore = ruleStore
        self.context = context
        self.defaults = defaults
    }

    /// Returns all flags in the rules, evaluated against the current context.
    ///
    /// Flags whose type wasn't recognized by this SDK release (e.g. a json flag served
    /// to an SDK that predates json flag support), and flags whose value for this context
    /// isn't one this release can read, are omitted rather than returned with an unusable
    /// value.
    ///
    /// This doesn't throw because the rules can't be loaded: the old rules are used. If there are none, it returns the
    /// entries of the `DefaultsCollection` as flags, in the order of their keys, or an empty array.
    ///
    /// - Throws: `CancellationError` if the calling task was cancelled before there were rules. The load goes on.
    public func all() async throws -> [Flag] {
        do {
            return try await allFromRules()
        } catch let error as CancellationError {
            throw error
        } catch {
            return defaults.keys().compactMap { key in
                defaults.get(key).map { createFlagFromDefault(key: key, value: $0) }
            }
        }
    }

    /// The same without the defaults: when there are no rules, it throws the reason.
    func allFromRules() async throws -> [Flag] {
        let (state, isCancelled) = await ruleStore.current()

        guard let rules = state.rules?.envelope else {
            throw isCancelled ? CancellationError() : state.error ?? ZenmanageError.fetchRules("The rules are not loaded yet")
        }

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
    /// If the rules can't be loaded, the old rules are used. If there are none, this falls back
    /// the same way. So does a call whose task is cancelled before there are rules; the load
    /// goes on for other callers.
    ///
    /// - Throws: `ZenmanageError.evaluation` if the flag is missing and has no default. When the
    ///   last load failed, the message says why.
    public func single(_ key: String, defaultValue: FlagValue? = nil) async throws -> Flag {
        let (state, isCancelled) = await ruleStore.current()
        let rules = state.rules?.envelope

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

        if isCancelled {
            throw ZenmanageError.evaluation("Flag not found: \(key) (cancelled before the rules were loaded)")
        }

        if let error = state.error {
            throw ZenmanageError.evaluation("Flag not found: \(key) (rules failed to load: \(error.localizedDescription))")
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

    /// Returns a new flag manager with the supplied evaluation context. It shares the rules with this one.
    public func withContext(_ context: Context) -> FlagManager {
        FlagManager(
            apiClient: apiClient,
            ruleEngine: ruleEngine,
            logger: logger,
            ruleStore: ruleStore,
            context: context,
            defaults: defaults
        )
    }

    /// Returns a new flag manager with the supplied defaults collection. It shares the rules with this one.
    public func withDefaults(_ defaults: DefaultsCollection) -> FlagManager {
        FlagManager(
            apiClient: apiClient,
            ruleEngine: ruleEngine,
            logger: logger,
            ruleStore: ruleStore,
            context: context,
            defaults: defaults
        )
    }

    /// Reports usage for a specific flag key.
    public func reportUsage(_ key: String, context: Context? = nil, defaultValue: FlagValue? = nil) {
        apiClient.reportUsage(key: key, context: context, defaultValue: defaultValue)
    }

    /// Loads the rules from the API, for this manager and all its copies, with a request made after this was called.
    ///
    /// It waits for a load in progress first, but not for the wait after a failed load. Calls that wait at the same time
    /// share one request.
    ///
    /// - Throws: The load error. The old rules then stay in use. `CancellationError` if the calling task was cancelled;
    ///   the load goes on for other callers.
    public func refreshRules() async throws {
        try await ruleStore.refresh()
    }

    private func usageContext() -> Context? {
        context.isAnonymousWithoutData ? nil : context
    }

    /// Resolves the default value that should be reported for usage tracking:
    /// the inline parameter if provided, otherwise a `DefaultsCollection` entry.
    private func resolveEffectiveDefault(key: String, defaultValue: FlagValue?) -> FlagValue? {
        defaultValue ?? defaults.get(key)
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