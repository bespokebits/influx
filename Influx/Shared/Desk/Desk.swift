// The Desk (ADR 0059): iPad and Mac's wide layout. A window's width chooses
// what it shows (`DeskLayout`); this is what one window's Desk holds: what
// the reading pane shows, which row it came from, and the counts the
// sidebar and the pane read from the store.
import Foundation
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
    /// Whether the folded pane has slid out over the timeline.
    var slidOver = false
    /// The sidebar's counts ahead of the reader's places.
    private(set) var tally = DeskTally.empty

    /// The pane's actions on posts and articles.
    @ObservationIgnored let interactions: RowInteractions
    @ObservationIgnored private let store: InfluxStore
    @ObservationIgnored private var watching: Task<Void, Never>?

    init(app: AppModel) {
        store = app.store
        interactions = RowInteractions(app: app)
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
        open = destination
        openRowKey = rowKey
        if arrangement == .folded { slidOver = true }
    }

    /// Closes the page, leaving the pane empty. A folded pane slides away.
    func close() {
        open = nil
        openRowKey = nil
        slidOver = false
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
