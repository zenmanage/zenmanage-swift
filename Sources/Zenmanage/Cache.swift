import Foundation

/// Cache interface used for storing serialized rules locally.
///
/// The SDK keeps the rules for 30 days longer than the configured cache TTL, for an app that restarts while the API can't
/// be reached, and `set(_:value:ttl:)` gets that longer time. A cache doesn't have to check how old the rules are, because
/// the entry says when they were requested.
///
/// The SDK calls the cache on a background queue, never on the main thread. Each `Zenmanage` instance makes one call at a
/// time, so a cache that several of them share must be thread-safe. If the cache throws, or takes longer than 10 seconds,
/// the SDK logs a warning and goes on without it.
///
/// A cache may evaluate a flag while the rules are being loaded: it gets the old rules, or the default. If it calls
/// `refreshRules()` then, that throws. The SDK recognizes such a call by a task-local value, so a cache must not wait for
/// one that it makes in a detached task or on another queue.
public protocol RuleCache {
    func get(_ key: String) throws -> String?
    func set(_ key: String, value: String, ttl: TimeInterval) throws
    func delete(_ key: String) throws
    func clear() throws
}

private struct CachedValue: Codable {
    let value: String
    let expiresAt: Date
}

/// UserDefaults-backed cache for iOS apps.
///
/// An app and its extensions can share one, with the `UserDefaults` of their app group.
public final class UserDefaultsRuleCache: RuleCache {
    private let userDefaults: UserDefaults
    private let namespace: String
    private let now: () -> Date
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    public init(userDefaults: UserDefaults = .standard, namespace: String = "com.zenmanage.cache") {
        self.userDefaults = userDefaults
        self.namespace = namespace
        now = Date.init
    }

    /// With another clock, for tests.
    init(userDefaults: UserDefaults, namespace: String, now: @escaping () -> Date) {
        self.userDefaults = userDefaults
        self.namespace = namespace
        self.now = now
    }

    public func get(_ key: String) throws -> String? {
        guard let data = userDefaults.data(forKey: makeKey(key)) else {
            return nil
        }

        // An entry that has expired or can't be decoded stays until the next `set` replaces it. Another process, such as
        // an app extension, may have just done that, and its entry must not be deleted.
        do {
            let cachedValue = try decoder.decode(CachedValue.self, from: data)
            return cachedValue.expiresAt < now() ? nil : cachedValue.value
        } catch {
            throw ZenmanageError.cache("Failed to decode cached rules: \(error.localizedDescription)")
        }
    }

    public func set(_ key: String, value: String, ttl: TimeInterval) throws {
        let cachedValue = CachedValue(value: value, expiresAt: now().addingTimeInterval(ttl))

        do {
            let data = try encoder.encode(cachedValue)
            userDefaults.set(data, forKey: makeKey(key))
        } catch {
            throw ZenmanageError.cache("Failed to encode cached rules: \(error.localizedDescription)")
        }
    }

    public func delete(_ key: String) throws {
        userDefaults.removeObject(forKey: makeKey(key))
    }

    public func clear() throws {
        for key in userDefaults.dictionaryRepresentation().keys where key.hasPrefix("\(namespace).") {
            userDefaults.removeObject(forKey: key)
        }
    }

    private func makeKey(_ key: String) -> String {
        "\(namespace).\(key)"
    }
}

/// Simple in-memory cache useful for tests and ephemeral sessions.
public final class InMemoryRuleCache: RuleCache {
    private let lock = NSLock()
    private var storage: [String: CachedValue] = [:]
    private let now: () -> Date

    public init() {
        now = Date.init
    }

    /// With another clock, for tests.
    init(now: @escaping () -> Date) {
        self.now = now
    }

    public func get(_ key: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }

        guard let cachedValue = storage[key] else {
            return nil
        }

        if cachedValue.expiresAt < now() {
            storage.removeValue(forKey: key)
            return nil
        }

        return cachedValue.value
    }

    public func set(_ key: String, value: String, ttl: TimeInterval) throws {
        lock.lock()
        storage[key] = CachedValue(value: value, expiresAt: now().addingTimeInterval(ttl))
        lock.unlock()
    }

    public func delete(_ key: String) throws {
        lock.lock()
        storage.removeValue(forKey: key)
        lock.unlock()
    }

    public func clear() throws {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }
}

/// Cache implementation that disables persistence entirely.
public struct NullRuleCache: RuleCache {
    public init() {}

    public func get(_ key: String) throws -> String? {
        nil
    }

    public func set(_ key: String, value: String, ttl: TimeInterval) throws {}
    public func delete(_ key: String) throws {}
    public func clear() throws {}
}