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
    /// What the reading pane shows; nil for the articles ahead of the
    /// reader's place.
    private(set) var open: ReaderDestination?
    /// The timeline row the open page came from, by merge key: the spine's
    /// bar sits level with it. Nil for a page opened from elsewhere.
    private(set) var openRowKey: String?
    /// What the window shows, from its width. The timeline opens pages in
    /// the pane only while it isn't `.phone`.
    var arrangement: DeskLayout.Arrangement = .phone
    /// Whether the folded pane has slid out over the timeline.
    var slidOver = false
    /// The counts ahead of the reader's place, for the view on screen.
    private(set) var tally = DeskTally.empty

    /// The pane's actions on posts and articles.
    @ObservationIgnored let interactions: RowInteractions
    @ObservationIgnored private let store: InfluxStore
    @ObservationIgnored private var watching: Task<Void, Never>?
    @ObservationIgnored private var watchedView: String?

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

    /// Back to the articles ahead. A folded pane slides back to its tab.
    func close() {
        open = nil
        openRowKey = nil
        slidOver = false
        VideoPlayback.stop()
    }

    // MARK: Ahead

    /// The article `offset` places after the open one among the articles
    /// ahead, when the open page is one of them.
    func article(after offset: Int) -> TimelineRow? {
        guard let index = openArticleIndex else { return nil }
        let articles = tally.ahead.articles
        let next = index + offset
        return articles.indices.contains(next) ? articles[next] : nil
    }

    /// Where the open page is among the articles ahead, from 0.
    var openArticleIndex: Int? {
        guard let key = openRowKey, case .article = open else { return nil }
        return tally.ahead.articles.firstIndex { $0.mergeKey == key }
    }

    /// Opens an article from the list of those ahead, marking it read as a
    /// tap on its row does.
    func read(_ row: TimelineRow) {
        guard let address = row.url, let url = URL(string: address) else { return }
        interactions.markRead(row)
        // Not a toggle: the list's own row never closes the page.
        open = .article(ArticleDestination(row: row, url: url))
        openRowKey = row.mergeKey
        if arrangement == .folded { slidOver = true }
    }

    /// Follows the store's counts for `viewID`, the view on screen. A new
    /// view replaces the last one's watch.
    func watch(viewID: String) {
        guard viewID != watchedView else { return }
        watchedView = viewID
        watching?.cancel()
        let store = store
        watching = Task { [weak self] in
            do {
                for try await tally in store.observeDeskTally(showing: viewID) {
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
        watchedView = nil
    }
}
