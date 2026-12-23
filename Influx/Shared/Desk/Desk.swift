// The Desk (ADR 0059): iPad and Mac's wide layout. A window's width chooses
// what it shows (`DeskLayout`); this is what one window's Desk holds: what
// the reading pane shows, which row it came from, and the counts the
// sidebar reads from the store.
import Foundation
#if os(macOS)
import AppKit
#endif
import Observation
import InfluxKit

@MainActor
@Observable
final class Desk {
    /// What the reading pane shows; nil with nothing open.
    private(set) var open: ReaderDestination?
    /// The timeline row the open page came from, by merge key: the spine's
    /// bar sits level with it. Nil for a page opened from elsewhere.
    private(set) var openRowKey: String?
    /// What the window shows, from its width. The timeline opens pages in
    /// the pane only while it isn't `.phone`.
    var arrangement: DeskLayout.Arrangement = .phone

    /// Where the reader left the divider: the pane's width beside the
    /// timeline, and its width over it. Nil until they move it.
    private(set) var paneWidth: Double?
    private(set) var overlayWidth: Double?
    /// The divider is being dragged. The timeline's rows keep their width
    /// until it stops.
    private(set) var dividerMoves = false
    private static let paneWidthKey = "InfluxReadingPaneWidth"
    private static let overlayWidthKey = "InfluxReadingOverlayWidth"
    /// Unit tests keep nothing, so one test's drag can't reach another.
    private static var defaults: UserDefaults? { AppSettings.isUnitTestHost ? nil : .standard }

    private static func stored(_ key: String) -> Double? {
        let width = defaults?.double(forKey: key) ?? 0
        return width > 0 ? width : nil
    }

    /// Moves the divider so the pane is `proposed` wide in a Desk `width`
    /// wide, or as near as both columns allow.
    func moveDivider(to proposed: Double, in width: Double) {
        dividerMoves = true
        if arrangement == .folded {
            overlayWidth = DeskLayout.slideOverWidth(in: width, chosen: proposed.rounded())
        } else if let pane = DeskLayout.paneWidth(in: width, chosen: proposed.rounded(), standard: .infinity) {
            paneWidth = pane
        }
    }

    /// The divider stopped: the next page opens at the same width, after a
    /// relaunch too.
    func settleDivider() {
        guard dividerMoves else { return }
        dividerMoves = false
        if let paneWidth { Self.defaults?.set(paneWidth, forKey: Self.paneWidthKey) }
        if let overlayWidth { Self.defaults?.set(overlayWidth, forKey: Self.overlayWidthKey) }
    }

    #if os(macOS)
    @ObservationIgnored weak var window: NSWindow?
    /// AppKit can deliver intermediate widths synchronously while SwiftUI
    /// is still arranging the columns. Don't measure rows against those.
    @ObservationIgnored private(set) var resizing = false
    @ObservationIgnored private var originalFrame: NSRect?
    @ObservationIgnored private var expandedX: CGFloat?
    @ObservationIgnored private var fullScreenExit: (any NSObjectProtocol)?
    private(set) var extraWidth: CGFloat = 0

    private func expandWindow() {
        guard originalFrame == nil, let window, !window.styleMask.contains(.fullScreen),
              let screen = window.screen,
              let expanded = DeskLayout.expandedFrame(window.frame, visible: screen.visibleFrame,
                                                       by: paneWidth ?? DeskLayout.standardExpansion) else { return }
        let original = window.frame
        originalFrame = original
        resizing = true
        defer { resizing = false }
        extraWidth = expanded.width - original.width
        window.setFrame(expanded, display: false)
        expandedX = window.frame.minX
        extraWidth = max(0, window.frame.width - original.width)
    }

    private func restoreWindow() {
        guard let originalFrame, let window else { return }
        extraWidth = 0
        // AppKit owns the frame in full screen. Keep the original width
        // until AppKit has put the window back on the desktop.
        if window.styleMask.contains(.fullScreen) {
            guard fullScreenExit == nil else { return }
            fullScreenExit = NotificationCenter.default.addObserver(
                forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.didExitFullScreen() }
            }
            return
        }
        self.originalFrame = nil
        var frame = window.frame
        frame.size.width = originalFrame.width
        // Undo our shift unless the reader moved the window themselves.
        if frame.minX == expandedX { frame.origin.x = originalFrame.minX }
        expandedX = nil
        if let screen = window.screen {
            frame = window.constrainFrameRect(frame, to: screen)
        }
        resizing = true
        defer { resizing = false }
        window.setFrame(frame, display: false)
    }

    private func didExitFullScreen() {
        if let fullScreenExit { NotificationCenter.default.removeObserver(fullScreenExit) }
        fullScreenExit = nil
        if open == nil {
            restoreWindow()
        } else if let originalFrame, let window {
            // The reader reopened in full screen. Keep its space until close.
            extraWidth = max(0, window.frame.width - originalFrame.width)
        }
    }

    isolated deinit {
        if let fullScreenExit { NotificationCenter.default.removeObserver(fullScreenExit) }
    }
    #endif

    /// The sidebar's counts ahead of the reader's places.
    private(set) var tally = DeskTally.empty

    /// The pane's actions on posts and articles.
    @ObservationIgnored let interactions: RowInteractions
    @ObservationIgnored private let store: InfluxStore
    @ObservationIgnored private var watching: Task<Void, Never>?

    init(app: AppModel) {
        store = app.store
        interactions = RowInteractions(app: app)
        paneWidth = Self.stored(Self.paneWidthKey)
        overlayWidth = Self.stored(Self.overlayWidthKey)
    }

    /// Whether the timeline opens pages here rather than in a sheet.
    var showsPane: Bool { arrangement != .phone }

    /// Shows `destination` in the pane, from the row with `rowKey`. The
    /// page already open, opened again, closes, like a second click on a
    /// selected row.
    func show(_ destination: ReaderDestination, rowKey: String?) {
        if open?.identity == destination.identity {
            close()
            return
        }
        let firstPage = open == nil
        open = destination
        openRowKey = rowKey
        #if os(macOS)
        if firstPage { expandWindow() }
        #endif
    }

    /// Remove the reader and return to the original browsing width.
    func close() {
        open = nil
        openRowKey = nil
        // The divider goes with the pane, even in the middle of a drag.
        settleDivider()
        #if os(macOS)
        restoreWindow()
        #endif
        VideoPlayback.stop()
    }

    /// Follows the store's counts, once however often it is asked.
    func watch() {
        guard watching == nil else { return }
        let store = store
        watching = Task { [weak self] in
            do {
                for try await tally in store.observeDeskTally() {
                    guard let self, !Task.isCancelled else { return }
                    if tally != self.tally { self.tally = tally }
                    // A count moves with every row read: let a burst of
                    // writes settle before reading the store again.
                    try await Task.sleep(for: .seconds(1))
                }
            } catch {}
        }
    }

    func stop() {
        watching?.cancel()
        watching = nil
    }
}
