import XCTest
@testable import Zenmanage

/// Many tasks evaluate, refresh and cancel at random, while the API fails at random.
final class RulesStressTests: XCTestCase {
    private static let tasks = 24

    /// The time runs a thousand times as fast, so the TTL and the wait of ten seconds take ten milliseconds.
    private static let speed: TimeInterval = 1000
    private static let ttl: TimeInterval = 10

    private static let duration: TimeInterval = 3
    /// A slow machine gets more time to make every kind of event happen.
    private static let longestDuration: TimeInterval = 9

    private struct Counts {
        var evaluated = 0
        var duringALoad = 0
        var refreshed = 0
        var failed = 0
        var cancelled = 0
        var reloaded = 0
        /// The newest version that an evaluation has served.
        var served = 0
        var loading = 0
        var problems = Set<String>()
    }

    private let counts = Locked(Counts())
    private let started = Date()

    private var elapsed: TimeInterval {
        Date().timeIntervalSince(started)
    }

    /// Never the same millisecond twice, so that a request is never as old as the one before it.
    private static func fastClock() -> RulesClock {
        let start = RulesClock.system.now().monotonic
        let last = Locked<TimeInterval>(0)

        return RulesClock {
            let passed = (RulesClock.system.now().monotonic - start) * speed
            let wall = last.update { last in
                last = max(passed, last + 0.001)
                return last
            }
            return Moment(monotonic: passed, wall: 1_800_000_000 + wall)
        }
    }

    func testLoadsTakeTurnsAndRulesNeverGoBack() async throws {
        let counts = counts
        let api = FakeAPI { number in
            counts.update {
                $0.loading += 1
                if $0.loading > 1 {
                    $0.problems.insert("two loads at a time")
                }
            }
            defer { counts.update { $0.loading -= 1 } }

            if Int.random(in: 0..<3) == 0 {
                try await Task.sleep(nanoseconds: 1_000_000)
            } else {
                await Task.yield()
            }
            guard Int.random(in: 0..<3) > 0 else {
                throw FakeAPI.down
            }
            return rulesFile("\(number)")
        }
        let client = try Client(api, cache: InMemoryRuleCache(), ttl: Self.ttl, rulesClock: Self.fastClock())
        let managers = client.managers

        await withTaskGroup(of: Void.self) { group in
            for number in 0..<Self.tasks {
                group.addTask { [self] in
                    while elapsed < Self.duration || (!enoughHappened(api) && elapsed < Self.longestDuration) {
                        await act(managers[number % managers.count], api, client.store)
                    }
                }
            }
        }

        XCTAssertEqual(counts.value.problems, [])
        XCTAssertTrue(enoughHappened(api), "Too little happened: \(counts.value), \(api.requests) requests")
    }

    private func enoughHappened(_ api: FakeAPI) -> Bool {
        let now = counts.value
        return now.evaluated > 1000 && now.duringALoad > 20 && now.reloaded > 20 && now.refreshed > 20 && now.failed > 20
            && now.cancelled > 20 && api.requests > 50
    }

    /// Only half of the time: many refreshes in a row keep the rules so new that no evaluation has to load them.
    private var isTimeToRefresh: Bool {
        Int(elapsed * 10) % 2 == 0
    }

    private func act(_ flags: FlagManager, _ api: FakeAPI, _ store: RuleStore) async {
        let isRefresh = isTimeToRefresh && Int.random(in: 0..<100) == 0
        let call = Task { [self] in
            isRefresh ? try await refreshAndCheck(flags, api) : try await evaluateAndCheck(flags, store)
        }
        if Int.random(in: 0..<4) == 0 {
            if Bool.random() {
                await Task.yield()
            }
            call.cancel()
        }

        do {
            try await call.value
        } catch is CancellationError {
            counts.update { $0.cancelled += 1 }
        } catch {
            counts.update { _ = $0.problems.insert("\(error)") }
        }
    }

    private func evaluateAndCheck(_ flags: FlagManager, _ store: RuleStore) async throws {
        let before = counts.value.served
        let lastLoad = store.latestLoad
        // Not `single`, which hides that it was cancelled.
        let all = try await flags.all()
        let version = all.first.flatMap { Int($0.asString()) } ?? 0

        counts.update {
            $0.evaluated += 1
            if let load = store.latestLoad, load !== lastLoad, !load.isRefresh {
                $0.reloaded += 1
            }
            if lastLoad?.ended.isSet == false {
                $0.duringALoad += 1
            }
            if version < before {
                $0.problems.insert("rules went back")
            }
            $0.served = max($0.served, version)
        }
    }

    private func refreshAndCheck(_ flags: FlagManager, _ api: FakeAPI) async throws {
        let before = api.requests
        do {
            try await flags.refreshRules()
        } catch let error as ZenmanageError where error == FakeAPI.down {
            counts.update { $0.failed += 1 }
            return
        }

        let version = Int(try await flags.read()) ?? 0
        counts.update {
            $0.refreshed += 1
            if version <= before {
                $0.problems.insert("a refresh succeeded with rules from before it")
            }
            $0.served = max($0.served, version)
        }
    }
}
