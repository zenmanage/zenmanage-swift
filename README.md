# Zenmanage Swift SDK

[![CI](https://github.com/zenmanage/zenmanage-swift/actions/workflows/ci.yml/badge.svg)](https://github.com/zenmanage/zenmanage-swift/actions/workflows/ci.yml) [![Version](https://img.shields.io/github/v/release/zenmanage/zenmanage-swift)](https://github.com/zenmanage/zenmanage-swift/releases) [![License](https://img.shields.io/github/license/zenmanage/zenmanage-swift)](LICENSE) [![Codacy Badge](https://app.codacy.com/project/badge/Grade/bf62f8d9cc7f474599122f4b7f8d91a9)](https://app.codacy.com/gh/zenmanage/zenmanage-swift/dashboard?utm_source=gh&utm_medium=referral&utm_content=&utm_campaign=Badge_grade) [![Platform](https://img.shields.io/badge/platform-iOS%2013%2B-blue.svg)](https://developer.apple.com/ios/) [![Swift](https://img.shields.io/badge/Swift-5.9%2B-orange.svg)](https://swift.org)

Add Zenmanage feature flags to iOS apps with a native Swift package that mirrors the local-evaluation model used by the Zenmanage PHP and JavaScript SDKs.

## Features

- Native Swift implementation for iOS and Apple platform apps
- Local rule evaluation, with no request per flag
- Keeps your flags working in an outage, with the last rules it had
- Percentage rollouts with deterministic CRC32B bucketing
- `UserDefaults` cache by default, plus in-memory and null cache options
- Async/await-friendly public API
- Objective-C bridge for mixed-language apps
- Swift Package Manager support
- Inline documentation, runnable examples, and a tested public API surface

## Requirements

- iOS 13+
- Xcode 15+
- Swift 5.9+

## Key Compatibility

This SDK is for mobile runtimes and takes a mobile key or a client key.

- `mob_...`: supported
- `cli_...`: supported
- `srv_...`: rejected when the configuration is created. A server key grants server-side access and must never be bundled into an app, where anyone can extract it.

## Installation

### Swift Package Manager

Add the package in Xcode or `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/zenmanage/zenmanage-swift.git", from: "2.0.0")
]
```

Then depend on the `Zenmanage` product.

## Quick Start

```swift
import Zenmanage

let sdk = try Zenmanage(environmentToken: "mob_your_mobile_key_here")

let flag = try await sdk.flags().single("new-dashboard", defaultValue: false)

if flag.isEnabled() {
    showNewDashboard()
} else {
    showOldDashboard()
}
```

## Configuration

```swift
import Zenmanage

let configuration = try ZenmanageConfiguration(
    environmentToken: "mob_your_mobile_key_here",
    cacheTTL: 3600,
    cache: UserDefaultsRuleCache(),
    enableUsageReporting: true,
    requestTimeout: 10
)

let sdk = Zenmanage(configuration: configuration)
```

`requestTimeout` is how long, in seconds, a request may wait for data before it fails (default `10`, the same as the other Zenmanage SDKs). Usage reports are capped at 5 seconds. A rules fetch makes up to three attempts, each with two requests (the rules location, then the rules file), after which the load has failed and [the old rules or your defaults](#when-the-api-cant-be-reached) are used. A request that answers 401, 403 or 404 is not retried: a wrong key or a missing file won't fix itself. In the worst case of a network that never answers, a load takes about a minute at the default; lower `requestTimeout` if you'd rather give up sooner. Pass your own `urlSession` if you need proxy or certificate-pinning behavior.

### Cache Options

```swift
let persistent = try Zenmanage(
    environmentToken: "mob_your_mobile_key_here",
    cache: UserDefaultsRuleCache()
)

let ephemeral = try Zenmanage(
    environmentToken: "mob_your_mobile_key_here",
    cache: InMemoryRuleCache()
)

let uncached = try Zenmanage(
    environmentToken: "mob_your_mobile_key_here",
    cache: NullRuleCache()
)
```

- `UserDefaultsRuleCache`: the default. It survives a restart. An app and its extensions can share one, with the `UserDefaults` of their app group.
- `InMemoryRuleCache`: empty after a restart.
- `NullRuleCache`: nothing is saved. The rules stay in memory, and each start of the app loads them from the API.

You can also pass a `RuleCache` of your own. See [What the Cache Keeps](#what-the-cache-keeps) for what it gets.

`cacheTTL` is in seconds, an hour unless you set it. With 0, rules in memory never expire by themselves, and a new process asks the API first.

## Loading the Rules

The first evaluation loads the rules, and the first one after the cache TTL loads them again. Rules that come from the cache are used for the rest of their TTL. The time that a device sleeps counts.

The call that starts a load waits until it is done. During a reload, all other calls use the old rules and don't wait. There is never more than one load at a time, and it never runs on the main thread.

A flag manager and every copy made from it with `withContext(_:)` or `withDefaults(_:)` share the rules, so one load or refresh serves them all.

`refreshRules()` always asks the API, with a request made after you called it. If a load is in progress, it waits for that one first. Calls that wait at the same time share one request. To pick up a change as soon as the app comes back to the foreground, call it there:

```swift
try await sdk.flags().refreshRules()
```

### When the API Can't Be Reached

- Flags keep the values they had. If there are no rules yet, `single()` serves your default and `all()` returns the entries of your `DefaultsCollection`. Only `single()` for a flag with no default throws `ZenmanageError.evaluation`, as it does for any missing flag. Its message says why the rules failed to load.
- After a failed load, no evaluation asks the API again for 30 seconds, or for the cache TTL if that is shorter. `refreshRules()` doesn't wait. If it fails it throws, your flags keep the rules they had, and the 30 seconds start again.
- Each failed load logs one warning to your `ZenmanageLogger`. It gives the reason, and says if the old rules or your defaults are served. Each of its attempts also logs `Failed to fetch rules`.
- An app that is started again uses the rules it last saved, also if they are older than the cache TTL. The API is still asked first. This needs a cache that survives a restart, such as `UserDefaultsRuleCache`.
- The call that tries again waits for the result. If the API accepts connections but never answers, that takes about 30 seconds at the default `requestTimeout`: three attempts of 10 seconds.

### Cancellation

A load belongs to no single caller. If the task that called the SDK is cancelled, the call stops waiting at once, and the load goes on for the other callers and for the next call. That is not a failed load: nothing is logged and there is no wait. A task that is already cancelled starts no load.

What a cancelled call gives you:

- If there are rules in memory, `single()` and `all()` use them.
- If not, `single()` returns your default. Without one it throws `ZenmanageError.evaluation`. `all()` throws `CancellationError`, so that you don't take an empty list for the answer.
- `refreshRules()` throws `CancellationError`.

### What the Cache Keeps

The cache keeps the rules for 30 days past the TTL, for a start while the API can't be reached. A custom `RuleCache` gets that longer time as the `ttl` of `set(_:value:ttl:)`. It doesn't have to check how old the rules are, because the entry says when the API was asked for them, in the field `zenmanage_asked_at`. An entry without that field, such as a file you put there yourself, counts as new. The rest of the file is saved as it arrived.

The rules are cached under the key `zenmanage_rules_v3`. Versions 2.1.0 and 2.1.1 used `zenmanage_rules_v2`, and those before them `zenmanage_rules`. The SDK doesn't read the old keys, so the first load after upgrading fetches the rules once. An app that goes back to an older version doesn't read the new key, so it never gets rules that were kept past the TTL.

When several processes share a cache, a slow load in one of them doesn't put older rules back over newer ones that another has saved. The SDK checks just before it saves, without a lock, so two that save at the same moment can still end with the older rules until the next load.

A cache that throws, or that takes longer than 10 seconds, doesn't break an evaluation. The SDK logs a warning and goes on without it. It calls the cache on a background queue. Each `Zenmanage` instance makes one call at a time, so a cache of your own that several of them share must be thread-safe.

A cache or logger that evaluates a flag while the rules are being loaded gets the old rules, or your default. If it calls `refreshRules()` then, that throws. The SDK recognizes such a call by a task-local value, so a cache or logger must not block until one is done that it makes in a detached task or on another queue. The load doesn't see the task-local values of the call that started it either.

## Context-Based Evaluation

```swift
import Zenmanage

let context = Context(
    type: "user",
    name: "Taylor",
    identifier: "user-123",
    attributes: [
        Attribute("country", values: ["US"]),
        Attribute("plan", values: ["pro"]),
    ]
)

let flag = try await sdk.flags()
    .withContext(context)
    .single("premium-dashboard", defaultValue: false)
```

Rules are evaluated from the lowest `position` to the highest and the first match wins, whatever order they arrive in.

## Percentage Rollouts

```swift
let context = Context.single(type: "user", identifier: "user-123")
let flag = try await sdk.flags()
    .withContext(context)
    .single("new-checkout-flow", defaultValue: false)

if flag.isEnabled() {
    renderNewFlow()
}
```

The SDK hashes `salt:contextIdentifier` with CRC32B and assigns the context to a stable bucket from `0` to `99`. Increasing the rollout percentage only adds new users; it never flips an already-included user out of the rollout. A percentage below `0` includes nobody, and one above `100` includes everyone with an identifier.

## Default Values

```swift
let defaults = DefaultsCollection()
    .set("new-ui", bool: true)
    .set("checkout-variant", string: "control")
    .set("page-size", int: 20)
    .set("advanced-config", json: ["retries": 3, "timeout-ms": 5000])

let manager = sdk.flags().withDefaults(defaults)
let pageSize = try await manager.single("page-size").asNumber()

// A Dictionary or Array default (or an explicit `JSONValue`) synthesizes a `json`-typed
// flag rather than being coerced to a string.
let config = try await manager.single("advanced-config", defaultValue: ["retries": 3]).asJson()
```

## Value Types & Cross-Type Coercion

A flag's `type` is one of `boolean`, `string`, `number`, or `json`. Each type has a matching accessor (`asBool()`, `asString()`, `asNumber()`, `asJson()`), plus `isEnabled()` for boolean flags specifically. This is the reference other Zenmanage SDKs mirror, so the rules below are intentionally exact — not just "reasonable defaults."

**`asJson()`** returns the decoded value as a `JSONValue`, this SDK's minimal representation of an arbitrary JSON value (`.object([String: JSONValue])`, `.array([JSONValue])`, `.string`, `.number`, `.boolean`, `.null`). Both JSON objects (`{"a": 1}`) and JSON arrays (`[1, 2, 3]`) decode to their matching `JSONValue` case. `JSONValue` also conforms to `ExpressibleByDictionaryLiteral`/`ExpressibleByArrayLiteral`/`ExpressibleByStringLiteral`/etc., so Swift dictionary and array literals (like the `advanced-config` example above) can be passed anywhere a `JSONValue` is expected without spelling out the enum case.

**Calling the "wrong" accessor for a flag's type never throws.** Each accessor only recognizes its own value wrapper (`{"boolean": …}`, `{"string": …}`, `{"number": …}`, `{"json": …}`) and falls back to a safe zero value for every other type — it never attempts a lossy conversion between types:

| Called on →<br>Flag type ↓ | `asBool()` | `asString()` | `asNumber()` | `asJson()` |
|---|---|---|---|---|
| `boolean` | the bool | `""` | `0` | `.empty` (`.object([:])`) |
| `string` | `true` | the string | `0` | `.empty` |
| `number` | `true` | `""` | the number | `.empty` |
| `json` | `true` | `""` | `0` | the decoded value |

**`asBool()` on a `json` flag returns `true` unconditionally**, the same as every other non-boolean type — it doesn't inspect the decoded value. Use `isEnabled()`, not `asBool()`, when you specifically mean "is this boolean flag on" — `isEnabled()` returns `false` outright for any non-boolean flag instead. A `json` flag whose decoded value isn't itself an object or array (a bare JSON scalar such as `5` or `"x"`, which the API allows but which real flags won't normally use) makes `asJson()` return `.empty` too — the same safe-zero-value behavior as calling it on a non-json flag, rather than wrapping the scalar or throwing.

**Default values** passed to `single(key, defaultValue:)` or `DefaultsCollection` are typed from the Swift value itself: a Dictionary or Array default becomes a `json`-typed flag (not a stringified fallback), so `asJson()` on a missing flag with a Dictionary/Array default returns that value unchanged.

## Objective-C Support

The package includes Objective-C bridge classes for apps that still use Objective-C UI or shared layers.

```objective-c
@import Zenmanage;

ZMObjCZenmanage *sdk = [[ZMObjCZenmanage alloc] initWithEnvironmentToken:@"mob_your_mobile_key_here"
                                                                cacheTTL:@3600
                                                   enableUsageReporting:YES
                                                             apiEndpoint:@"https://api.zenmanage.com"
                                                                   error:nil];
```

```objective-c
ZMObjCContext *context = [[ZMObjCContext alloc] initWithType:@"user"
                                                        name:nil
                                                  identifier:@"user-123"
                                                  attributes:@[
    [[ZMObjCAttribute alloc] initWithKey:@"country" values:@[@"US"]]
]];

// Defaults can be a string, a number, a boolean, or an NSDictionary / NSArray for a json flag.
[[sdk flags] single:@"advanced-config"
       defaultValue:@{ @"retries": @3 }
            context:context
         completion:^(ZMObjCFlag *flag, NSError *error) {
    if (flag != nil) {
        NSDictionary *config = [flag asJson];
        NSLog(@"retries: %@", config[@"retries"]);
    }
}];

ZMObjCDefaultsCollection *defaults = [[ZMObjCDefaultsCollection alloc] init];
[[defaults setBool:YES forKey:@"new-ui"] setJson:@[@"us", @"ca"] forKey:@"allowed-regions"];

[[sdk flags] reportUsage:@"new-ui" context:context];
```

Primary bridge types:

- `ZMObjCZenmanage`
- `ZMObjCFlagManager`
- `ZMObjCContext`
- `ZMObjCAttribute`
- `ZMObjCDefaultsCollection`
- `ZMObjCFlag`

`NSDictionary` and `NSArray` defaults (and `setJson:forKey:`) hold strings, numbers, booleans, `NSNull`, and nested dictionaries and arrays; anything else inside them is stored as `null`.

## Examples

The package includes the same example set used by the other Zenmanage SDKs, adapted for Swift:

- [examples/simple-flags.swift](examples/simple-flags.swift)
- [examples/ab-testing.swift](examples/ab-testing.swift)
- [examples/caching.swift](examples/caching.swift)
- [examples/context-based-flags.swift](examples/context-based-flags.swift)
- [examples/defaults.swift](examples/defaults.swift)
- [examples/json-flags.swift](examples/json-flags.swift)
- [examples/percentage-rollouts.swift](examples/percentage-rollouts.swift)

## Testing

Run the package tests with coverage enabled:

```bash
swift test --enable-code-coverage
```

CI fails below 90% line coverage and also builds the package for iOS, which `swift test` (macOS) can't catch:

```bash
xcodebuild -scheme ZenmanageSwift -destination 'generic/platform=iOS' build
```

The suite covers configuration validation and request timeouts, the `UserDefaults`, in-memory and null caches (including a cache that can't be read or written), rule evaluation against the payload shape the API serves, rule ordering by `position`, rollout bucketing, rule fetching, sharing loads between callers, the wait after a failed load, saved rules, cancellation, a stress test, default handling, json flag decoding and coercion, tolerating unrecognized flag types and flags it can't read, hashed identifiers, and the Objective-C bridge.
