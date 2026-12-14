// The "Syncing in Progress" screen: when it covers the timeline, when it
// lifts, and which animation it shows (influx-dev #106).
import Foundation
import InfluxKit
import Testing
@testable import Influx

@MainActor
@Suite(.serialized) struct SyncingGateTests {
    private func gate(limit: Duration = .seconds(3), away: Duration = .seconds(30),
                      retryAfter: Duration = .milliseconds(500), placeLimit: Duration = .seconds(10),
                      defaults: UserDefaults? = nil) -> SyncingGate {
        SyncingGate(limit: limit, away: away, retryAfter: retryAfter, placeLimit: placeLimit,
                    placePoll: .milliseconds(20), defaults: defaults)
    }

    // MARK: A place waiting for the posts before it (influx-dev #119)

    #if os(iOS)
    @Test func firstActivationStartsAFreshReadEvenWithoutABackgroundTransition() throws {
        let sync = Sync(store: try InfluxStore.inMemory(), containerID: "test")
        let gate = sync.gate
        gate.placesPresented = nil
        let backgroundRead = DispatchTime.now()
        gate.fetched(began: backgroundRead)
        #expect(gate.coversTimeline)
        #expect(!gate.isShowing)
        sync.cameBack(after: .zero)
        #expect(gate.isShowing)
        gate.fetched(began: backgroundRead)
        #expect(gate.coversTimeline)
        gate.fetched(began: .now())
        #expect(!gate.coversTimeline)
        // A brief inactive interruption doesn't bring back the cover.
        sync.cameBack(after: .zero)
        #expect(!gate.coversTimeline)
    }
    #endif

    @Test func timedOutSyncStillWaitsForTheLocalPlaceAndDrawnRows() async throws {
        let gate = gate(limit: .milliseconds(40))
        var presented = false
        var content = SyncingGate.Content.drawing
        gate.placesPresented = { presented }
        gate.visibleContent = { content }
        gate.show()
        try await Task.sleep(for: .milliseconds(120))
        #expect(gate.coversTimeline)
        presented = true
        try await Task.sleep(for: .milliseconds(80))
        #expect(gate.coversTimeline)
        content = .ready
        try await Task.sleep(for: .milliseconds(100))
        #expect(gate.lifted == .slow)
    }

    @Test func visibleImagesCanFinishEarlyOrExhaustTheirOwnWait() async throws {
        let gate = gate()
        var content = SyncingGate.Content.loading
        gate.visibleContent = { content }
        gate.show()
        gate.syncFinished(.synced)
        try await Task.sleep(for: .milliseconds(100))
        #expect(gate.coversTimeline)
        content = .ready
        try await Task.sleep(for: .milliseconds(100))
        #expect(gate.lifted == .synced)

        gate.contentLimit = .milliseconds(80)
        content = .loading
        gate.show()
        gate.syncFinished(.synced)
        try await Task.sleep(for: .milliseconds(240))
        #expect(gate.lifted == .synced)
    }

    @Test func offlineWaitsForLocalDrawingButSkipsNetworkContent() async throws {
        let gate = gate()
        var content = SyncingGate.Content.drawing
        gate.visibleContent = { content }
        gate.placeLoading = { true }
        gate.show()
        gate.syncFinished(.failed(SyncStatus.offlineMessage))
        try await Task.sleep(for: .milliseconds(80))
        #expect(gate.coversTimeline)
        content = .loading
        try await Task.sleep(for: .milliseconds(100))
        #expect(gate.lifted == .offline)
    }

    @Test func stalledDrawingNeverHoldsTheCoverForever() async throws {
        let gate = gate(placeLimit: .milliseconds(100))
        gate.visibleContent = { .drawing }
        gate.show()
        gate.syncFinished(.synced)
        try await Task.sleep(for: .milliseconds(300))
        #expect(gate.lifted == .slow)
    }

    /// The sync brought a place this device can't show at the top yet,
    /// with its own fetch still bringing the posts before it: the screen
    /// stays until they're in.
    @Test func waitsForThePostsBeforeAStuckPlace() async throws {
        let gate = gate()
        var loading = true
        gate.placeLoading = { loading }
        gate.show()
        gate.syncFinished(.synced)
        try await Task.sleep(for: .milliseconds(200))
        #expect(gate.isShowing)
        loading = false
        try await Task.sleep(for: .milliseconds(200))
        #expect(!gate.isShowing)
        #expect(gate.lifted == .synced)
    }

    /// A slow or stuck fetch holds the screen only up to `placeLimit`
    /// from when it showed.
    @Test func waitsForThePostsOnlySoLong() async throws {
        let gate = gate(placeLimit: .milliseconds(300))
        gate.placeLoading = { true }
        gate.show()
        gate.syncFinished(.synced)
        #expect(gate.isShowing)
        try await Task.sleep(for: .milliseconds(600))
        #expect(!gate.isShowing)
        #expect(gate.lifted == .slow)
    }

    /// With nothing stuck, the screen lifts as soon as the sync lands.
    @Test func doesntWaitWhenNoPlaceIsStuck() {
        let gate = gate()
        gate.placeLoading = { false }
        gate.show()
        gate.syncFinished(.synced)
        #expect(!gate.isShowing)
    }

    /// A sync that fails lifts at once: the timeline stays on this
    /// device's own place.
    @Test func aFailedSyncDoesntWaitForPosts() {
        let gate = gate()
        gate.placeLoading = { true }
        gate.show()
        gate.syncFinished(.failed("Sign in to iCloud to sync"))
        #expect(!gate.isShowing)
        #expect(gate.lifted == .failed)
    }

    /// After a wake, a sync that found no network and then landed on a
    /// retry still waits for a stuck place, rather than lifting as offline
    /// at the limit.
    @Test func aSyncThatLandsAfterNoNetworkStillWaitsForThePlace() async throws {
        let gate = gate(limit: .milliseconds(200), retryAfter: .milliseconds(20))
        var loading = true
        gate.placeLoading = { loading }
        gate.show(waitingForNetwork: true)
        gate.syncFinished(.failed(SyncStatus.offlineMessage))
        try await Task.sleep(for: .milliseconds(50))
        gate.syncFinished(.synced)
        try await Task.sleep(for: .milliseconds(400))
        #expect(gate.isShowing)
        loading = false
        try await Task.sleep(for: .milliseconds(200))
        #expect(!gate.isShowing)
        #expect(gate.lifted == .synced)
    }

    /// The limit for the sync running out while the place waits doesn't
    /// lift the screen early.
    @Test func theSyncLimitDoesntCutTheWaitShort() async throws {
        let gate = gate(limit: .milliseconds(150))
        var loading = true
        gate.placeLoading = { loading }
        gate.show()
        gate.syncFinished(.synced)
        try await Task.sleep(for: .milliseconds(400))
        #expect(gate.isShowing)
        loading = false
        try await Task.sleep(for: .milliseconds(200))
        #expect(!gate.isShowing)
        #expect(gate.lifted == .synced)
    }

    @Test func coversTheTimelineUntilTheSyncLands() {
        let gate = gate()
        gate.show()
        #expect(gate.isShowing)
        gate.syncFinished(.synced)
        #expect(!gate.isShowing)
        #expect(gate.lifted == .synced)
    }

    @Test func goingIntoTheBackgroundCoversTheOldRowsUntilAFreshReturnRead() async throws {
        let gate = gate(limit: .milliseconds(35))
        gate.show()
        gate.prepareForReturn()
        // An earlier pass can finish, and the phone can remain suspended
        // longer than a normal catch-up, without uncovering the old rows.
        gate.fetched(began: .now())
        try await Task.sleep(for: .milliseconds(65))
        #expect(!gate.isShowing)
        #expect(gate.coversTimeline)

        let beforeReturn = DispatchTime.now()
        gate.show(waitingForNetwork: true)
        gate.fetched(began: beforeReturn)
        #expect(gate.coversTimeline)
        gate.fetched(began: .now())
        #expect(!gate.coversTimeline)
    }

    @Test func onlyAFreshFetchCanOpenWhileAnUploadIsStillPending() async throws {
        let gate = gate()
        var presented = false
        gate.placesPresented = { presented }
        gate.show()
        gate.fetched(began: DispatchTime(uptimeNanoseconds: 0))
        #expect(gate.isShowing)
        gate.fetched(began: .now())
        gate.syncFinished(.failed("upload failed"))
        #expect(gate.isShowing)
        presented = true
        try await Task.sleep(for: .milliseconds(100))
        #expect(gate.lifted == .synced)
    }

    @Test func waitsForTheTimelineToPresentTheCommittedPlace() async throws {
        let gate = gate()
        var presented = false
        gate.placesPresented = { presented }
        gate.show()
        gate.syncFinished(.synced)
        #expect(gate.isShowing)
        try await Task.sleep(for: .milliseconds(350))
        #expect(gate.isShowing)
        presented = true
        try await Task.sleep(for: .milliseconds(100))
        #expect(!gate.isShowing)
        #expect(gate.lifted == .synced)
    }

    // MARK: The places through Influx Sync (ADR 0053)

    /// Each showing reads the places through the server too; once iCloud
    /// lands, the screen waits for that read.
    @Test func waitsForTheInfluxSyncReadOfThePlaces() async throws {
        let gate = gate()
        let read = Gate()
        gate.setPlacesRead { await read.wait() }
        gate.show()
        gate.syncFinished(.synced)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await read.reads == 1)
        #expect(gate.isShowing)
        await read.open()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!gate.isShowing)
        #expect(gate.lifted == .synced)
    }

    /// A slow server never holds the screen past its own limit.
    @Test func aSlowInfluxSyncReadWaitsOnlyUntilTheLimit() async throws {
        let gate = gate(limit: .milliseconds(300))
        let read = Gate()
        gate.setPlacesRead { await read.wait() }
        gate.show()
        gate.syncFinished(.synced)
        #expect(gate.isShowing)
        try await Task.sleep(for: .milliseconds(600))
        #expect(!gate.isShowing)
        #expect(gate.lifted == .synced)
        await read.open()
    }

    /// Failing or offline, the screen lifts at once, whatever the read.
    @Test func aFailedSyncDoesntWaitForTheInfluxSyncRead() async {
        for phase in [SyncStatus.Phase.failed(SyncStatus.offlineMessage), .failed("Sign in to iCloud to sync")] {
            let gate = gate()
            let read = Gate()
            gate.setPlacesRead { await read.wait() }
            gate.show()
            gate.syncFinished(phase)
            #expect(!gate.isShowing)
            await read.open()
        }
    }

    /// Set while the screen is up, as at launch, the read starts at once.
    @Test func aReadSetWhileShowingStartsNow() async throws {
        let gate = gate()
        gate.show()
        let read = Gate()
        await read.open()
        gate.setPlacesRead { await read.wait() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await read.reads == 1)
    }

    @Test func returningFromBackgroundKeepsTheCoverThroughATransientOfflineResponse() throws {
        let sync = Sync(store: try InfluxStore.inMemory(), containerID: "test")
        sync.cameBack(after: .seconds(2), fromBackground: true)
        sync.gate.syncFinished(.failed(SyncStatus.offlineMessage))
        #expect(sync.gate.isShowing)
        sync.gate.placesPresented = nil
        sync.gate.fetched(began: .now())
        #expect(sync.gate.lifted == .synced)
    }

    @Test func liftsAtOnceOfflineOnThisDevicesPlace() {
        let gate = gate()
        gate.show()
        gate.syncFinished(.failed(SyncStatus.offlineMessage))
        #expect(!gate.isShowing)
        #expect(gate.lifted == .offline)
        #expect(SyncingOverlay.text(for: .offline)?.hasPrefix("Offline") == true)
    }

    @Test func liftsAtOnceWhenTheSyncFailsAnotherWay() {
        let gate = gate()
        gate.show()
        gate.syncFinished(.failed("Sign in to iCloud to sync"))
        #expect(gate.lifted == .failed)
    }

    @Test func givesUpWaitingAfterTheLimit() async throws {
        let gate = gate(limit: .milliseconds(200))
        gate.show()
        try await Task.sleep(for: .milliseconds(400))
        #expect(!gate.isShowing)
        #expect(gate.lifted == .slow)
    }

    /// A sync that lands, or a limit that runs out, from an earlier showing
    /// doesn't lift the screen shown since.
    @Test func anEarlierShowingDoesntLiftALaterOne() async throws {
        let gate = gate(limit: .milliseconds(300))
        gate.placesPresented = {
            try? await Task.sleep(for: .milliseconds(150))
            return true
        }
        gate.show()
        gate.syncFinished(.synced)
        try await Task.sleep(for: .milliseconds(50))
        gate.show()
        try await Task.sleep(for: .milliseconds(200))
        #expect(gate.isShowing)
        #expect(gate.lifted == nil)
        // Lifted before leaving, so no other test meets a held timeline.
        gate.syncFinished(.failed("done"))
    }

    /// Only the app's own screen holds its timelines, so a gate made in a
    /// test never stops another test's timeline. Checked without a pause,
    /// so no other test runs while it holds.
    @Test func onlyTheAppsScreenHoldsTheTimeline() {
        let gate = gate()
        gate.show()
        #expect(!SyncingGate.holdsTimeline)
        SyncingGate.app = gate
        #expect(SyncingGate.holdsTimeline)
        gate.syncFinished(.synced)
        #expect(!SyncingGate.holdsTimeline)
        SyncingGate.app = nil
    }

    @Test func comingBackShowsItOnlyAfterAWhileAway() {
        let gate = gate(away: .seconds(30))
        gate.cameBack(after: .seconds(5))
        #expect(!gate.isShowing)
        gate.cameBack(after: .seconds(45))
        #expect(gate.isShowing)
        gate.syncFinished(.synced)
    }

    /// Just after a wake the network may not be back: finding none, the
    /// screen asks for the sync again rather than lifting.
    @Test func wakingWaitsForTheNetwork() async throws {
        let gate = gate(limit: .seconds(2), retryAfter: .milliseconds(50))
        var retries = 0
        gate.retry = { retries += 1 }
        gate.show(waitingForNetwork: true)
        gate.syncFinished(.failed(SyncStatus.offlineMessage))
        #expect(gate.isShowing)
        try await Task.sleep(for: .milliseconds(200))
        #expect(retries == 1)
        gate.syncFinished(.synced)
        #expect(!gate.isShowing)
        #expect(gate.lifted == .synced)
    }

    @Test func runningOutOfTimeWithNoNetworkSaysOffline() async throws {
        let gate = gate(limit: .milliseconds(200), retryAfter: .seconds(10))
        gate.show(waitingForNetwork: true)
        gate.syncFinished(.failed(SyncStatus.offlineMessage))
        try await Task.sleep(for: .milliseconds(400))
        #expect(!gate.isShowing)
        #expect(gate.lifted == .offline)
    }

    /// Waiting for the network is only for the showing that asked for it.
    @Test func otherShowingsLiftAtOnceOffline() {
        let gate = gate()
        gate.show(waitingForNetwork: true)
        gate.syncFinished(.synced)
        gate.show()
        gate.syncFinished(.failed(SyncStatus.offlineMessage))
        #expect(gate.lifted == .offline)
    }

    /// Asked again while up, as when the Mac and then its display wake, the
    /// screen keeps its animation.
    @Test func askedAgainWhileUpKeepsItsAnimation() throws {
        let defaults = try #require(UserDefaults(suiteName: "SyncingGateTests-\(UUID())"))
        let gate = gate(defaults: defaults)
        gate.show()
        let first = gate.scene
        gate.show(waitingForNetwork: true)
        #expect(gate.scene == first)
        #expect(gate.isShowing)
        gate.syncFinished(.synced)
    }

    @Test func aSyncNoOneWaitsForChangesNothing() {
        let gate = gate()
        gate.syncFinished(.failed(SyncStatus.offlineMessage))
        #expect(!gate.isShowing)
        #expect(gate.lifted == nil)
    }

    @Test func aLandedOrSlowSyncNeedsNoNote() {
        #expect(SyncingOverlay.text(for: .synced) == nil)
        #expect(SyncingOverlay.text(for: .slow) == nil)
        #expect(SyncingOverlay.text(for: .offline) != nil)
        #expect(SyncingOverlay.text(for: .failed) != nil)
    }

    @Test func neverShowsTheSameAnimationTwiceRunning() throws {
        let defaults = try #require(UserDefaults(suiteName: "SyncingGateTests-\(UUID())"))
        let gate = gate(defaults: defaults)
        var last: SyncingScene?
        var seen: Set<SyncingScene> = []
        for _ in 0..<60 {
            gate.show()
            #expect(gate.scene != last)
            last = gate.scene
            seen.insert(gate.scene)
            gate.syncFinished(.synced)
        }
        // All six take turns.
        #expect(seen == Set(SyncingScene.allCases))
    }

    @Test func remembersTheLastAnimationAcrossLaunches() throws {
        let defaults = try #require(UserDefaults(suiteName: "SyncingGateTests-\(UUID())"))
        defaults.set(SyncingScene.ribbon.rawValue, forKey: SyncingGate.lastSceneKey)
        var picked: SyncingScene?
        let gate = SyncingGate(defaults: defaults) { last in
            picked = last
            return .masthead
        }
        gate.show()
        #expect(picked == .ribbon)
        #expect(defaults.string(forKey: SyncingGate.lastSceneKey) == SyncingScene.masthead.rawValue)
        gate.syncFinished(.synced)
    }

    /// The catch-up ending is what lifts the screen.
    @Test func statusTellsWhenACatchUpEnds() async throws {
        let status = SyncStatus(minimumShown: .zero)
        var ended: [SyncStatus.Phase] = []
        status.onCaughtUp = { ended.append($0) }
        status.finished(failure: nil, began: .now())
        #expect(ended == [.synced])
        // A background poll while not catching up says nothing.
        status.finished(failure: nil, began: .now())
        #expect(ended == [.synced])
        status.began()
        status.finished(failure: "CKError 3 networkUnavailable", began: .now())
        #expect(ended == [.synced, .failed(SyncStatus.offlineMessage)])
    }

    /// Each scene keeps its motion in the loop: the same moment one period
    /// on looks the same.
    @Test func scenesLoop() {
        typealias M = SyncingMotion
        #expect(M.loop(0.5, 2) == M.loop(2.5, 2))
        #expect(M.loop(0.1, 2, delay: 0.3) == 0)
        #expect(SyncingScenes.fall(0.9, from: 0.55, depth: 52) == 52)
        #expect(SyncingScenes.fall(0.5, from: 0.55, depth: 52) == 0)
    }
}

/// Holds a read until the test lets it go.
private actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var reads = 0

    func wait() async {
        reads += 1
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}
