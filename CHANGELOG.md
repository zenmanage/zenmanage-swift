# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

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
