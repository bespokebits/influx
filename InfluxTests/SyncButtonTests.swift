// The sync button: which state it shows, and where the mark's dots go.
import CoreGraphics
import Foundation
import Testing
@testable import Influx

@MainActor
@Suite struct SyncStatusTests {
    @Test func aShownSyncCirclesForAtLeastAMoment() async throws {
        let status = SyncStatus(minimumShown: .milliseconds(100))
        status.finished(failure: nil, began: .now())
        try await SyncServiceTests.eventually { status.phase == .synced }
        #expect(status.phase == .synced)
        let began = ContinuousClock.now
        status.began()
        #expect(status.phase == .syncing)
        status.finished(failure: nil, began: .now())
        #expect(status.phase == .syncing)
        try await SyncServiceTests.eventually { status.phase == .synced }
        #expect(status.phase == .synced)
        #expect(ContinuousClock.now - began >= .milliseconds(100))
    }

    /// The background polls don't animate, but they report failures, and
    /// the next one that works clears it.
    @Test func backgroundPollsOnlyShowAndClearFailures() async throws {
        let status = SyncStatus(minimumShown: .zero)
        status.finished(failure: nil, began: .now())
        status.finished(failure: nil, began: .now())
        #expect(status.phase == .synced)
        status.finished(failure: "CKError 3 networkUnavailable Network Unavailable", began: .now())
        #expect(status.phase == .failed("You're offline"))
        status.finished(failure: nil, began: .now())
        #expect(status.phase == .synced)
    }

    @Test func aFailureWinsOverTheWaitToRest() async throws {
        let status = SyncStatus(minimumShown: .milliseconds(100))
        status.finished(failure: nil, began: .now())
        try await SyncServiceTests.eventually { status.phase == .synced }
        status.began()
        status.finished(failure: nil, began: .now())
        status.finished(failure: "CKError 9 notAuthenticated", began: .now())
        try await Task.sleep(for: .milliseconds(200))
        #expect(status.phase == .failed("Sign in to iCloud to sync"))
        // Tapping retries.
        status.began()
        #expect(status.phase == .syncing)
    }

    /// An older pass that overlapped neither ends a shown sync nor clears
    /// a newer failure.
    @Test func anOlderPassDoesntSpeakForANewerOne() async throws {
        let status = SyncStatus(minimumShown: .zero)
        status.finished(failure: nil, began: .now())
        let olderPoll = DispatchTime.now()
        try await Task.sleep(for: .milliseconds(20))
        status.began()
        status.finished(failure: nil, began: olderPoll)
        #expect(status.phase == .syncing)
        status.finished(failure: nil, began: .now())
        #expect(status.phase == .synced)

        // Tapped twice: the pass from the first tap doesn't end the second.
        status.began()
        let firstTap = DispatchTime.now()
        try await Task.sleep(for: .milliseconds(20))
        status.began()
        status.finished(failure: nil, began: firstTap)
        #expect(status.phase == .syncing)
        status.finished(failure: nil, began: .now())
        #expect(status.phase == .synced)

        let anotherOlderPoll = DispatchTime.now()
        try await Task.sleep(for: .milliseconds(20))
        status.finished(failure: "CKError 4 networkFailure", began: .now())
        status.finished(failure: nil, began: anotherOlderPoll)
        #expect(status.phase == .failed("You're offline"))
        status.finished(failure: nil, began: .now())
        #expect(status.phase == .synced)

        // A newer pass finished first: the older one's failure is stale.
        let olderStill = DispatchTime.now()
        try await Task.sleep(for: .milliseconds(20))
        status.finished(failure: nil, began: .now())
        status.finished(failure: "CKError 4 networkFailure", began: olderStill)
        #expect(status.phase == .synced)
    }

    @Test func aWallClockCorrectionDoesNotChangeWhichHandoffFinishedLast() {
        let status = SyncStatus(minimumShown: .zero)
        let before = DispatchTime.now()
        let after = before + .seconds(1)
        let corrected = Date(timeIntervalSince1970: 1_000)
        status.finished(failure: nil, began: before, at: corrected.addingTimeInterval(120))
        status.finished(failure: nil, began: after, at: corrected)
        status.finished(failure: "CKError 4 networkFailure", began: before, at: corrected)
        #expect(status.lastSynced == corrected)
        #expect(status.phase == .synced)
    }

    /// The timeline holds its reading place while a sync is under way.
    @Test func catchingUpLastsUntilTheSyncLands() async throws {
        let status = SyncStatus(minimumShown: .zero)
        #expect(status.phase == .starting)
        #expect(status.isCatchingUp)
        status.finished(failure: nil, began: .now())
        #expect(!status.isCatchingUp)
        #expect(status.phase == .synced)
        status.began()
        #expect(status.isCatchingUp)
        status.finished(failure: "CKError 4 networkFailure", began: .now())
        #expect(!status.isCatchingUp)
    }

    @Test func repeatedStartsEndOneCatchUpAndTheNextStillRuns() {
        let status = SyncStatus(minimumShown: .zero)
        var ended: [SyncStatus.Phase] = []
        status.onCaughtUp = { ended.append($0) }
        status.finished(failure: nil, began: .now())
        #expect(ended == [.synced])
        status.began()
        status.began()
        #expect(status.isCatchingUp && ended == [.synced])
        status.finished(failure: nil, began: .now())
        #expect(ended == [.synced, .synced])
        status.began()
        #expect(status.isCatchingUp)
        status.finished(failure: nil, began: .now())
        #expect(ended == [.synced, .synced, .synced])
    }

    /// The status panel: when sync last worked, the latest problems with
    /// repeats moved to the top, and what went up and came down.
    @Test func thePanelKeepsTheLastSyncProblemsAndCounts() async throws {
        let status = SyncStatus(minimumShown: .zero)
        #expect(status.lastSynced == nil)
        status.finished(failure: "CKError 4 networkFailure", began: .now())
        #expect(status.lastSynced == nil)
        status.finished(failure: "CKError 9 notAuthenticated", began: .now())
        status.finished(failure: "CKError 3 networkUnavailable", began: .now())
        #expect(status.problems.map(\.message) == ["You're offline", "Sign in to iCloud to sync"])
        status.finished(failure: nil, began: .now())
        #expect(status.lastSynced != nil)
        #expect(status.problems.count == 2)
        for i in 0..<20 { status.finished(failure: "iCloud trouble \(i)", began: .now()) }
        #expect(status.problems.count == SyncStatus.problemLimit)
        #expect(status.problems.first?.message == "iCloud trouble 19")

        status.tally(sent: 3, received: 0)
        status.tally(sent: 1, received: 5)
        #expect(status.sent == 4 && status.received == 5)
    }

    @Test func failuresReadAsPlainWords() {
        #expect(SyncStatus.message(for: "CKError 25 quotaExceeded") == "Your iCloud storage is full")
        #expect(SyncStatus.message(for: "CKError 15 serverRejectedRequest") == "iCloud didn't sync")
        #expect(SyncStatus.message(for: "iCloud sync couldn't start") == "iCloud sync couldn't start")
    }
}
