import Foundation
import Testing
@testable import InfluxKit

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)
private let feed = Source(id: "rss:https://example.com/feed", kind: .rss, title: "Example", url: "https://example.com/feed", colorIndex: 1)
private let other = Source(id: "rss:https://example.com/other", kind: .rss, title: "Other", url: "https://example.com/other", colorIndex: 2)

/// A pass that threw gives no outcome for the sources it began.
@Suite struct AbandonedRefresh {
    private let interval = RefreshCadence.interval(for: feed, onScreen: true)

    @Test func aPassThatThrewIsNotTriedAgainAtOnce() throws {
        var schedule = RefreshSchedule(jitter: { 1 })
        var now = t0
        for failures in 1...3 {
            #expect(schedule.begin([feed], onScreen: true, at: now).map(\.id) == [feed.id])
            schedule.abandon([feed.id], at: now)
            #expect(!schedule.isFetching(feed.id) && schedule.failures(of: feed.id) == failures)
            let due = try #require(schedule.nextDue([feed], onScreen: true, after: now))
            #expect(due == now.addingTimeInterval(RefreshCadence.wait(interval: interval, failures: failures)))
            #expect(due > now)
            now = due
        }
        // One that works ends it.
        _ = schedule.begin([feed], onScreen: true, at: now)
        schedule.finish(feed.id, .fetched(newItems: 0), at: now)
        #expect(schedule.failures(of: feed.id) == 0)
    }

    @Test func aSourceThatReportedKeepsItsOutcome() {
        var schedule = RefreshSchedule(jitter: { 1 })
        _ = schedule.begin([feed, other], onScreen: true, at: t0)
        schedule.finish(feed.id, .fetched(newItems: 0), at: t0)
        schedule.abandon([feed.id, other.id], at: t0)
        #expect(schedule.failures(of: feed.id) == 0 && schedule.failures(of: other.id) == 1)
    }

    @Test func aCancelledPassIsOnlyEnded() {
        var schedule = RefreshSchedule(jitter: { 1 })
        _ = schedule.begin([feed], onScreen: true, at: t0)
        schedule.abandon([feed.id], at: t0, cancelled: true)
        #expect(!schedule.isFetching(feed.id) && schedule.failures(of: feed.id) == 0)
        #expect(schedule.isDue(feed.id, interval: interval, at: t0))
    }
}
