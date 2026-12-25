import Foundation
import Synchronization
import Testing
@testable import InfluxKit

/// How long the ring of a pull to refresh goes on. The limits that end a
/// wait here are short and what they are compared with is long, so a busy
/// machine doesn't matter.
@Suite struct PullsToRefresh {
    /// A pass over the feeds, in a task of its own, that ends when told to.
    private final class SlowPass: Sendable {
        private let gate = AsyncStream<Void>.makeStream()
        let task: Task<Void, Never>

        init() {
            let opened = gate.stream
            task = Task { for await _ in opened { break } }
        }

        func end() { gate.continuation.yield() }
    }

    @Test func isDoneOnceTheRefreshAndTheSyncAre() async {
        let steps = Mutex<[String]>([])
        let finished = await PullToRefresh.finishes(since: .now, limit: .seconds(60), refresh: {
            steps.withLock { $0.append("refreshed") }
        }, isSyncing: {
            steps.withLock { steps in
                steps.append("looked")
                return steps.count < 4
            }
        })
        #expect(finished)
        #expect(steps.withLock { $0 } == ["refreshed", "looked", "looked", "looked"])
    }

    @Test func aRefreshThatGoesOnIsLeftToItAtTheLimit() async {
        let pass = SlowPass()
        let began = ContinuousClock.now
        let finished = await PullToRefresh.finishes(since: began, limit: .milliseconds(50), refresh: { await pass.task.value }, isSyncing: { false })
        #expect(!finished)
        #expect(ContinuousClock.now - began < .seconds(30))
        // The pass itself wasn't cancelled, and ends in its own time.
        #expect(!pass.task.isCancelled)
        pass.end()
        await pass.task.value
    }

    @Test func aSyncThatGoesOnIsNotShownAsDone() async {
        let finished = await PullToRefresh.finishes(since: .now, limit: .milliseconds(300), refresh: {}, isSyncing: { true })
        #expect(!finished)
    }

    @Test func theLimitCountsFromThePull() async {
        #expect(PullToRefresh.limit == .seconds(10))
        let pass = SlowPass()
        let called = ContinuousClock.now
        // Pulled a minute ago: nothing of the minute is left.
        let finished = await PullToRefresh.finishes(since: called - .seconds(60), limit: .seconds(60), refresh: { await pass.task.value }, isSyncing: { false })
        #expect(!finished)
        #expect(ContinuousClock.now - called < .seconds(30))
        pass.end()
    }
}
