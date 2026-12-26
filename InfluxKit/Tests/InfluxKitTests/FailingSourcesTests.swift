import Foundation
import Testing
@testable import InfluxKit

/// A source is raised only once its problem has outlasted a day by its own
/// fetch attempts, and an unreachable one only while others still fetch.
@Suite struct FailingSourcesTests {
    private let t0 = Date(timeIntervalSince1970: 1_793_000_000)
    private let day = FailingSources.threshold

    private func state(_ id: String, failing problem: SourceProblem? = nil, since: Date? = nil, tried: Date? = nil, succeeded: Date? = nil) -> SourceFetchState {
        var state = SourceFetchState(sourceID: id)
        state.problem = problem
        state.problemSince = since
        state.lastAttemptAt = tried ?? succeeded
        state.lastSuccessAt = succeeded
        return state
    }

    @Test(arguments: [0.0, FailingSources.threshold - 60])
    func aProblemIsQuietUntilAnotherAttemptAfterADay(triedAfter: TimeInterval) {
        let states = [
            state("feed", failing: .offline, since: t0, tried: t0 + triedAfter),
            state("other", succeeded: t0 + 2 * day),
        ]
        #expect(FailingSources.ids(in: states).isEmpty)
    }

    @Test func anUnreachableFeedIsRaisedWhileOthersFetch() {
        let states = [
            state("feed", failing: .offline, since: t0, tried: t0 + day + 60),
            state("other", succeeded: t0 + day + 30),
        ]
        #expect(FailingSources.ids(in: states) == ["feed"])
    }

    @Test(arguments: [false, true])
    func anOfflineDeviceRaisesNothing(fetchedBeforeGoingOffline: Bool) {
        // Exercise both an outage from the start and losing the
        // connection after another source fetched successfully.
        let lastSuccess = fetchedBeforeGoingOffline ? t0 + day + 30 : t0 - 60
        let states = [
            state("feed", failing: .offline, since: t0, tried: t0 + day + 600),
            state("other", failing: .offline, since: t0 + day + 600, tried: t0 + day + 600, succeeded: lastSuccess),
        ]
        #expect(FailingSources.ids(in: states).isEmpty)
    }

    @Test func eachOfflineFeedNeedsASuccessAfterItsOwnThreshold() {
        let states = [
            state("older", failing: .offline, since: t0, tried: t0 + 2 * day),
            state("newer", failing: .offline, since: t0 + 60, tried: t0 + 2 * day),
            state("other", succeeded: t0 + day),
        ]
        #expect(FailingSources.ids(in: states) == ["older"])
    }

    @Test func anAnsweringServerNeedsNoOtherSource() {
        let states = [state("gone", failing: .notFound, since: t0, tried: t0 + day)]
        #expect(FailingSources.ids(in: states) == ["gone"])
    }

    @Test func oldestProblemFirst() {
        let states = [
            state("newer", failing: .badResponse, since: t0 + 60, tried: t0 + 2 * day),
            state("older", failing: .notFound, since: t0, tried: t0 + 2 * day),
        ]
        #expect(FailingSources.ids(in: states) == ["older", "newer"])
    }
}
