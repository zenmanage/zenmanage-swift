# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [2.2.0] - 2026-12-28

### Fixed

- An outage of the API no longer makes every `single()` and `all()` ask it again, up to three times, and wait for it. After a failed load, evaluations wait 30 seconds before they ask again, or the cache TTL if that is shorter. Until then they use the old rules, or your defaults if there are none. `refreshRules()` doesn't wait. (ZEN-1765)
- Calls at the same time share one load of the rules. Before, each made its own requests. This goes for a flag manager and every copy made from it with `withContext(_:)` or `withDefaults(_:)`. (ZEN-1765)
- An app that starts while the API can't be reached now uses the rules it last saved, also when they are older than the cache TTL. Before, it got your defaults. The API is still asked first, and the saved rules are used only when that fails. This needs a cache that survives a restart, such as the default `UserDefaultsRuleCache`. (ZEN-1765)
- `all()` no longer throws when the rules can't be loaded. It returns the old rules' flags. If there are no rules yet, it returns the entries of your `DefaultsCollection`, in the order of their keys, or an empty array. The Objective-C `allWithContext:completion:` still reports the error when there are no rules. (ZEN-1765)
- `refreshRules()` no longer drops the rules before it has new ones. When it fails it still throws, and your flags keep the rules they had. It waits for a load in progress before it makes its own request. (ZEN-1765)
- A failed load logs one warning, not one for every evaluation. It says why the load failed, and if the old rules or your defaults are served. Each attempt still logs `Failed to fetch rules`. (ZEN-1765)
- A task that is cancelled while it waits for the rules no longer breaks off the load, which others may be waiting for, and no longer logs warnings. (ZEN-1765)
- A slow load no longer puts older rules back in the cache when another process, such as an app extension, has saved newer ones in the meantime. (ZEN-1765)
- `UserDefaultsRuleCache` no longer deletes an entry when it reads one that has expired or can't be decoded. Another process may have just replaced it. The next save replaces it. (ZEN-1765)
- With an infinite `cacheTTL`, `UserDefaultsRuleCache` failed to save the rules. (ZEN-1765)

### Changed

- The rules are loaded again after the cache TTL, which is an hour unless you set it. Before, an app that had loaded its rules kept them until you called `refreshRules()` or the app was started again. The first call after the TTL waits for the new rules, and other calls use the old ones in the meantime. With a `cacheTTL` of 0, rules in memory still never expire by themselves. (ZEN-1765)
- The cache keeps the rules for 30 days past the cache TTL. A custom `RuleCache` now gets that longer time as the `ttl` of `set(_:value:ttl:)`, 68 years at most. (ZEN-1765)
- The rules are cached under a new key, `zenmanage_rules_v3`, with the time they were requested in the field `zenmanage_asked_at`. The first load after upgrading fetches the rules once. An app that goes back to an older version doesn't read the new key, so it never gets rules that were kept past the TTL. If your own code reads, writes or deletes the cached rules by name, use the new key. (ZEN-1765)
- A cancelled `all()` or `refreshRules()` throws `CancellationError`, not `ZenmanageError.fetchRules`, so you can tell it from an outage. A cancelled `all()` that has rules returns them. A cancelled `single()` still returns the flag, or your default if there are no rules. (ZEN-1765)
- When the rules can't be loaded, the `ZenmanageError.evaluation` that `single()` throws for a flag without a default says why in its message. (ZEN-1765)
- A load runs in a detached task. A custom cache, logger or `URLProtocol` that read task-local values of the call that started it gets none. A custom `RuleCache` is called on a background queue, one call at a time for each `Zenmanage` instance. If a call takes longer than 10 seconds, the SDK logs a warning and goes on without it. (ZEN-1765)

## [2.1.1] - 2026-12-20

### Fixed

- A flag whose value the SDK can't read is now treated as missing, so `single()` serves your default and `all()` leaves it out. Before, `single()` returned an empty flag (`asString()` was `""`), even when you passed a default. This covers an unreadable base value, an unreadable value on the rule that matches, and an unreadable rollout value. A flag with an unreadable base value still serves a readable value from a matching rule or rollout.
- A flag with a base value and an active rollout that has no value of its own is no longer dropped when the rules file is read, so everyone got your default. A rollout with no value of its own (a `target` of `[]`, `{}` or `null`, or one with no value) is now ignored, rules and all, and the base value is served, as in the JavaScript, Java and Kotlin SDKs. A rollout whose value the SDK can't read still makes the flag missing for the people it serves.
- A flag with no value of its own and an active rollout is no longer dropped when the rules file is read. That is the state of a flag whose only published value is rolling out, with a `target` of `[]`. A context inside the rollout is now served the rollout value, and `all()` lists the flag. A context outside the rollout, or with no identifier, gets your default, and `all()` leaves the flag out. A flag with an empty `target` and no readable rollout is still treated as missing. Rules on the flag's own, missing value are not evaluated.

## [2.1.0] - 2026-12-16

### Added

- The SDK can evaluate rules files that list identifiers as hashes. The API is starting to hash the identifiers of context and segment rules, so that the rules file no longer lists who you target in plain text. This is not encryption: someone who already knows or can guess an identifier can still check whether it is listed. When a file says its identifiers are hashed, the SDK hashes your context's identifier the same way (SHA-256 of the file's salt and the identifier, with CryptoKit) before comparing. Your code doesn't change, and percentage rollouts still use the identifier as you set it. A file that hashes identifiers in a way this version doesn't know matches no context or segment rule, and the SDK logs a warning.
- A hashed identifier matches only when it is written with the same Unicode code points as the one you targeted. Until now an accented letter written as one code point also matched the same letter written as two.

### Changed

- Rules are now cached under the key `zenmanage_rules_v2` (before, `zenmanage_rules`), so that an older version of the SDK never reads hashed rules after a downgrade. The first load after you upgrade fetches the rules from the API. If your own code reads, writes or deletes the cached rules by name, use the new key.

## [2.0.3] - 2026-12-14

### Fixed

- One flag the SDK can't read, such as a flag with no `type`, no `target` or a `target` of `[]`, no longer makes the whole rules file fail to load. That flag is treated as missing (`single()` serves your default and `all()` leaves it out), every other flag still evaluates, and a cached rules file is kept. The skipped flag's key is logged as a warning.
- A rollout percentage outside 0 to 100 no longer makes `single()` and `all()` throw. Below 0 includes nobody, and above 100 includes everyone with an identifier.

## [2.0.2] - 2026-12-13

### Fixed

- A rules fetch that gets a 401, 403 or 404, from the API or the CDN, is no longer retried. The SDK made 3 attempts; it now makes one, then serves your defaults. 429, 5xx and network errors still get 3 attempts.

## [2.0.1] - 2026-12-12

### Security

- The SDK no longer sends your environment key (`X-ZEN-API-KEY`) when it downloads the rules file
  from the CDN. The CDN does not need it. The key is now sent only to the Zenmanage API.

## [2.0.0] - 2026-12-04

### Changed

- **Breaking:** `asBool()`, `asString()` and `asNumber()` now follow the cross-SDK coercion table, as the README already described. A flag answers `asString()` and `asNumber()` only for its own type, and `asBool()` is `true` for every non-boolean flag. The same change applies to `FlagValue.boolValue`, `stringValue` and `numberValue`, and to the Objective-C bridge. Code that works today can get different values:
  - `asBool()` returned `false` for a number `0`, a string `""`, `"0"` or `"false"`. It now returns `true`. To read a boolean flag, use `isEnabled()`.
  - `asString()` returned `"true"`, `"false"` or `"42"` for a boolean or number flag. It now returns `""`.
  - `asNumber()` returned `1` or `0` for a boolean flag and `42` for the string `"42"`. It now returns `0`.
- `FlagValue.description` still shows the value for logs and debugging (`"true"`, `"42"`). It no longer goes through `stringValue`.

### Fixed

- `notequal` and `notin` rules on the `context` selector now match a context whose type none of the rule's targets apply to. A rule targeting the user `alice` with `notin` now matches an organization context; before, it matched only other users.
- A context with an empty identifier (`""`) no longer matches `context` or `segment` rules, negated or not. It's treated the same as a context with no identifier.

## [1.0.2] - 2026-11-29

### Fixed

- `segment` rules now count every member of the segment. `equal` matched only the first member, and `notequal` matched every other member of the segment. `notequal` and `notin` now also match when the segment is empty or has no member of the context's type. A rule whose member list is missing or can't be read matches nothing. `context` rules are unchanged.

### Changed

- Pinned GitHub Actions to commit SHAs. No SDK behavior changes.

## [1.0.1] - 2026-10-30

### Changed

- Maintenance release with no SDK behavior changes. Adds community health files and README badges, and updates the CI checkout action.

## [1.0.0] - 2026-10-19

First public release.

### Added
- Native async/await API for fetching and evaluating flags: `Zenmanage`, `FlagManager` (`single`, `all`, `withContext`, `withDefaults`, `reportUsage`, `refreshRules`), `Context`, `Attribute`, and `DefaultsCollection`.
- Local rule evaluation after a single rules fetch. Rules are evaluated from the lowest `position` to the highest and the first match wins; rules that share a position, or have none, keep the payload order.
- Deterministic percentage rollouts using CRC32B bucketing.
- `boolean`, `string`, `number` and `json` flags. `Flag.asJson()` returns the decoded value as a `JSONValue` (`.object`/`.array`/`.string`/`.number`/`.boolean`/`.null`), which conforms to the `ExpressibleBy...` literal protocols so Swift dictionary and array literals work directly. A Dictionary or Array default passed to `single(key, defaultValue:)` or `DefaultsCollection.set(_:json:)` produces a `json`-typed flag. Calling the "wrong" accessor never throws; each accessor falls back to a safe zero value, matching the cross-SDK coercion contract.
- A flag with a `type` this release doesn't recognize no longer fails the whole rules payload. It is logged once and treated like a missing flag, falling back to your default.
- `single()` falls back to the default you provided (or a `DefaultsCollection` entry) instead of throwing when the rules can't be loaded, e.g. an invalid key or no network. An explicit `refreshRules()` still surfaces its own failure.
- Environment tokens must be a mobile key (`mob_...`) or a client key (`cli_...`). Server keys (`srv_...`) are rejected when the configuration is created: a server key bundled into an app can be extracted by anyone.
- `UserDefaults`, in-memory, and null rule caches.
- `ZenmanageConfiguration(requestTimeout:)` (and the matching `Zenmanage(environmentToken:requestTimeout:)` parameter) sets how long a request may wait for data before it fails. It defaults to 10 seconds, the same as the other Zenmanage SDKs; usage reports are capped at 5 seconds.
- `ZenmanageSDK.version`, the version reported to the API in the `X-ZEN-CLIENT-AGENT` header.
- Objective-C bridge types for mixed-language apps, including JSON defaults (`setJson:forKey:` and `NSDictionary`/`NSArray` defaults) and `reportUsage:context:`.
- Swift Package Manager distribution, documentation, and examples (including `examples/json-flags.swift`).
