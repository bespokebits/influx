import Foundation
import Observation

/// The "Syncing in Progress" screen, and when it shows. It covers the
/// timeline from launch, and on coming back after a while, until the
/// catch-up sync lands, so the reader can't scroll from a place another
/// device has since moved on from: a scroll then would be the last move,
/// win everywhere, and lose their place (influx-dev #106).
///
/// The sync ends on success, failure or after `limit`. The phone also
/// waits for the visible rows to draw, even on a local fallback. When
/// the place another device sent is still stuck among
/// this device's newest rows while its own fetch brings the posts before
/// it, the screen waits for those too, up to `placeLimit` from when it
/// showed (influx-dev #119): a scroll in that time would lose the place.
///
/// Where Influx Sync carries the places too (ADR 0053), each showing reads
/// them there as well, and once iCloud's read lands the screen waits for
/// that read, but never past `limit` from when it showed: a slow server
/// never holds the screen longer than a slow iCloud would.
@MainActor
@Observable
final class SyncingGate {
    /// How the screen last lifted, which says what the note under the bar
    /// tells the reader.
    enum Lift: Equatable {
        /// The sync landed: the timeline is on the place it brought.
        case synced
        /// No network: the timeline is on this device's own place.
        case offline
        /// The sync failed some other way.
        case failed
        /// iCloud took longer than `limit`.
        case slow
    }

    private(set) var isShowing = false
    /// The iPhone covers its old rows on entering the background. A fetch
    /// that finishes while it is away cannot reveal them on the next return.
    private var awaitsReturn = false
    var coversTimeline: Bool { isShowing || awaitsReturn }

    func prepareForReturn() {
        awaitsReturn = true
    }

    /// The animation shown this time.
    private(set) var scene: SyncingScene = .inTray
    /// How it lifted last, or nil while showing or before it ever has.
    private(set) var lifted: Lift?

    /// The app's own screen. Gates made elsewhere, as in tests, hold nothing.
    static weak var app: SyncingGate?

    /// True while the app's screen is up. The timelines read it to refuse
    /// every way of moving the reader that the SwiftUI cover doesn't stop
    /// by itself: VoiceOver, keys, the Mac's wheel and scroller, the status
    /// bar and jumps from menus.
    static var holdsTimeline: Bool { app?.coversTimeline == true }

    /// The longest the screen waits for the sync.
    @ObservationIgnored let limit: Duration
    /// How long the app must have been away for coming back to show it.
    @ObservationIgnored let away: Duration
    /// How long a wait for the network leaves between tries.
    @ObservationIgnored let retryAfter: Duration
    /// The longest the screen stays up, from when it showed, while the
    /// place it brought waits for this device's own posts before it.
    @ObservationIgnored let placeLimit: Duration
    /// Once the catch-up commits, check that the open timelines have
    /// actually displayed that version of the reading place.
    @ObservationIgnored var placesPresented: (() async -> Bool)?
    /// Only the phone waits for its first screen of content. Once the rows
    /// are drawn, give refreshes and images a short, shared grace period.
    enum Content { case drawing, loading, ready }
    @ObservationIgnored var visibleContent: (() -> Content)?
    @ObservationIgnored var contentLimit: Duration = .milliseconds(1_500)
    /// Whether a place from another device is still stuck among this
    /// device's newest rows, with a fetch under way that can bring the
    /// posts before it. Asked when the screen would lift, and every
    /// `placePoll` after that while it says yes.
    @ObservationIgnored var placeLoading: () -> Bool = { false }
    @ObservationIgnored let placePoll: Duration
    /// When the screen showed this time.
    @ObservationIgnored private var shownSince: ContinuousClock.Instant = .now
    /// Influx Sync's read of the places, asked for at each showing.
    @ObservationIgnored private var readPlaces: (@MainActor () async -> Void)?
    /// Whether the read asked for at this showing has ended.
    @ObservationIgnored private var placesRead = true
    @ObservationIgnored var holdPostPages: ((Task<Void, Never>) -> Void)?
    @ObservationIgnored private var placeWait: Task<Void, Never>?
    /// Told how the screen lifted, each time it does.
    @ObservationIgnored var onLift: ((Lift) -> Void)?
    /// Asks for the sync again, while waiting for the network.
    @ObservationIgnored var retry: (() -> Void)?
    @ObservationIgnored private var waitsForNetwork = false
    /// Whether a sync found no network while waiting for it, so running out
    /// of time means offline rather than slow.
    @ObservationIgnored private var sawOffline = false
    @ObservationIgnored private let pick: (SyncingScene?) -> SyncingScene
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var round = 0
    @ObservationIgnored private var requestedAt = DispatchTime(uptimeNanoseconds: 0)
    @ObservationIgnored private var receivedChanges = false
    @ObservationIgnored private var timer: Task<Void, Never>?

    static let lastSceneKey = "InfluxSyncingSceneLast"

    init(limit: Duration = .seconds(3), away: Duration = .seconds(30),
         retryAfter: Duration = .milliseconds(500), placeLimit: Duration = .seconds(10),
         placePoll: Duration = .milliseconds(100), defaults: UserDefaults? = .standard,
         pick: @escaping (SyncingScene?) -> SyncingScene = { SyncingScene.random(after: $0) }) {
        self.limit = limit
        self.away = away
        self.retryAfter = retryAfter
        self.placeLimit = placeLimit
        self.placePoll = placePoll
        self.defaults = defaults
        self.pick = pick
    }

    /// Covers the timeline until the sync under way lands: at launch, and
    /// on coming back. Asked again while up, as when the Mac wakes and its
    /// display wakes a moment later, it keeps its animation and waits for
    /// the sync asked for since.
    ///
    /// `waitingForNetwork`: just after a wake the network may not be back
    /// yet, so a sync that finds no network asks for another (`retry`)
    /// rather than lifting, until `limit`.
    func show(waitingForNetwork: Bool = false) {
        round += 1
        requestedAt = .now()
        receivedChanges = false
        let mine = round
        if !isShowing || awaitsReturn {
            let last = defaults?.string(forKey: Self.lastSceneKey).flatMap(SyncingScene.init(rawValue:))
            scene = pick(last)
            defaults?.set(scene.rawValue, forKey: Self.lastSceneKey)
            sawOffline = false
            shownSince = .now
        }
        waitsForNetwork = waitingForNetwork || (isShowing && waitsForNetwork)
        lifted = nil
        isShowing = true
        awaitsReturn = false
        startPlacesRead()
        timer?.cancel()
        placeWait?.cancel()
        placeWait = nil
        let deadline = min(ContinuousClock.now + limit, shownSince + placeLimit)
        timer = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            self.liftOnPlace(self.sawOffline ? .offline : .slow, round: mine)
        }
    }

    /// Reads the places through Influx Sync at each showing, starting now
    /// when the screen is up.
    func setPlacesRead(_ read: @escaping @MainActor () async -> Void) {
        readPlaces = read
        if isShowing { startPlacesRead() }
    }

    private func startPlacesRead() {
        guard let readPlaces else { return }
        placesRead = false
        let mine = round
        let read = Task { [weak self] in
            await readPlaces()
            guard let self, self.round == mine else { return }
            self.placesRead = true
        }
        holdPostPages?(read)
    }

    /// Whether the screen needs no longer wait for Influx Sync's read.
    private var placesSettled: Bool {
        placesRead || ContinuousClock.now >= shownSince + limit
    }

    /// The first active scene has no recorded time away.
    func cameBack(after time: Duration, waitingForNetwork: Bool = false) {
        guard awaitsReturn || time >= away else { return }
        show(waitingForNetwork: waitingForNetwork)
    }

    /// Only a read requested since this return can uncover the timeline.
    /// The sync button continues to report the outgoing part of the pass.
    func fetched(began: DispatchTime) {
        guard began >= requestedAt else { return }
        syncFinished(.synced)
    }

    /// The sync the screen waits for has finished, in `phase`.
    func syncFinished(_ phase: SyncStatus.Phase) {
        guard isShowing, !receivedChanges else { return }
        let mine = round
        switch phase {
        case .failed(let message) where message == SyncStatus.offlineMessage && waitsForNetwork:
            // Waking, the network can take a few seconds to come back.
            sawOffline = true
            Task { [weak self, retryAfter] in
                try? await Task.sleep(for: retryAfter)
                guard let self, self.isShowing, self.round == mine, !self.receivedChanges else { return }
                self.retry?()
            }
        case .failed(let message):
            liftOnPlace(message == SyncStatus.offlineMessage ? .offline : .failed, round: mine)
        case .starting, .syncing:
            return
        case .synced:
            receivedChanges = true
            sawOffline = false
            liftOnPlace(.synced, round: mine)
        }
    }

    /// Network completion and row presentation are separate. Check both
    /// under the cover. An independent deadline also covers a stalled read.
    private func liftOnPlace(_ how: Lift, round: Int) {
        guard isShowing, round == self.round else { return }
        timer?.cancel()
        placeWait?.cancel()
        let failed = how == .offline || how == .failed
        let presented = how == .synced || visibleContent != nil ? placesPresented : nil
        let waitsForPlaces = how == .synced
        guard visibleContent != nil || presented != nil || (!failed && placeLoading()) || (waitsForPlaces && !placesSettled)
        else { return lift(how, round: round) }

        let deadline = failed ? min(shownSince + placeLimit, .now + contentLimit) : shownSince + placeLimit
        timer = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.lift(failed ? how : .slow, round: round)
        }
        placeWait = Task { [weak self, placePoll] in
            var contentDeadline: ContinuousClock.Instant?
            while let self, !Task.isCancelled, self.isShowing, self.round == round {
                if failed || !self.placeLoading(), !waitsForPlaces || self.placesSettled,
                   await presented?() != false, failed || !self.placeLoading() {
                    guard !Task.isCancelled else { return }
                    if self.contentReady(offline: failed, deadline: &contentDeadline) {
                        self.lift(how, round: round)
                        return
                    }
                }
                try? await Task.sleep(for: placePoll)
            }
        }
    }

    private func contentReady(offline: Bool, deadline: inout ContinuousClock.Instant?) -> Bool {
        switch visibleContent?() ?? .ready {
        case .drawing: return false
        case .ready: return true
        case .loading:
            if offline { return true }
            if let deadline { return .now >= deadline }
            deadline = .now + contentLimit
            return false
        }
    }

    private func lift(_ how: Lift, round: Int) {
        guard isShowing, round == self.round else { return }
        timer?.cancel()
        timer = nil
        placeWait?.cancel()
        placeWait = nil
        waitsForNetwork = false
        isShowing = false
        lifted = how
        onLift?(how)
    }
}

/// The animations the screen rotates through, one picked at random each
/// time, never the same twice running.
enum SyncingScene: String, CaseIterable, Sendable {
    /// The icon: three slips drop into the tray.
    case inTray
    /// Dots in the source colours stream down into the tray.
    case confluence
    /// A broadsheet page prints line by line, and a row is marked.
    case pressRun
    /// A timeline scrolls, slows, and a bookmark drops on a row.
    case ribbon
    /// "Influx" inks in letter by letter over a running rule.
    case masthead
    /// The sync mark: the dots circle and drop into the tray.
    case threeSlips

    static func random(after last: SyncingScene?) -> SyncingScene {
        var generator = SystemRandomNumberGenerator()
        return random(after: last, using: &generator)
    }

    static func random(after last: SyncingScene?, using generator: inout some RandomNumberGenerator) -> SyncingScene {
        let choices = allCases.filter { $0 != last }
        return choices.randomElement(using: &generator)!
    }
}
