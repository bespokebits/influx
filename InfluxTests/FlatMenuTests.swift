import SwiftUI
import Testing
import InfluxKit
@testable import Influx

@MainActor
@Suite struct FlatMenuTests {
    @Test func viewActionsAndCounts() {
        let saved = SavedView(id: "morning", name: "Morning", sourceIDs: ["seed:bluesky"], sortIndex: 0)
        let service = SavedView.serviceViewID(.bluesky)
        let tally = DeskTally(views: [SavedView.allID: 17, saved.id: 3, service: 11, SavedView.bookmarksID: 9],
                              serviceColors: [.bluesky: 6])
        var opened: [LibrarySheet] = []
        var selections: [String] = []
        var settings = false
        let rows = ViewMenu.items(selected: saved.id, name: saved.name, saved: [saved],
                                  sources: SeedFeed.sources, tally: tally, settings: { settings = true },
                                  open: { opened.append($0) }, select: { selections.append($0) })
        #expect(rows.map(\.title) == ["Settings", "New View", "Edit Morning…", "Add RSS Feed", "Add Account",
                                      "All", "Bookmarks", "Morning", "Bluesky", "Mastodon", "RSS", "All sources…"])
        #expect(rows.filter(\.startsSection).map(\.title) == ["New View", "All", "Bluesky"])
        #expect(rows.filter(\.selected).map(\.title) == ["Morning"])
        #expect(rows.compactMap(\.unread) == [17, 3])
        #expect(rows.first { $0.title == "Bluesky" }?.dot == 6)
        for row in rows { row.action() }
        #expect(settings)
        #expect(opened == [.newView, .editView(saved.id), .addFeed, .chooseAccount, .sources])
        #expect(selections == [SavedView.allID, SavedView.bookmarksID, saved.id, service,
                               SavedView.serviceViewID(.mastodon), SavedView.serviceViewID(.rss)])
    }

    @Test func selectionReplacesIconAndReadViewsHaveNoNumber() {
        let saved = SavedView(id: "read", name: "Read", sourceIDs: [], sortIndex: 0)
        let sammy = Source(id: "sample", kind: .sammyFeed, title: "Sample", colorIndex: 6)
        let tally = DeskTally(views: [SavedView.allID: 0, saved.id: 0], serviceColors: [.rss: 5, .sammy: 6])
        let rows = ViewMenu.items(selected: SavedView.allID, name: "All", saved: [saved],
                                  sources: SeedFeed.sources + [sammy], tally: tally,
                                  settings: {}, open: { _ in }, select: { _ in })
        #expect(rows.first { $0.selected }?.leadingSymbol == "checkmark")
        #expect(rows.first { $0.title == saved.name }?.leadingSymbol == "rectangle.stack")
        #expect(rows.compactMap(\.unread).isEmpty)
        #expect(rows.first { $0.title == "RSS" }?.dot == 6)
        #expect(rows.first { $0.title == "Sammy" }?.dot == 5)
    }

    @Test func noEditorForBookmarksOrSources() {
        for id in [SavedView.bookmarksID, SavedView.serviceViewID(.rss)] {
            let rows = ViewMenu.items(selected: id, name: "", saved: [], sources: [], tally: .empty,
                                      settings: {}, open: { _ in }, select: { _ in })
            #expect(!rows.contains { $0.id == "edit-view" || $0.id == "all-sources" })
        }
    }

    @Test func keyboardWrapsAndClosesBeforeActivation() {
        let menus = FlatMenus()
        var chosen = false
        let items = [
            FlatMenuItem(id: "a", title: "A") {},
            FlatMenuItem(id: "b", title: "B") { chosen = menus.active == nil }
        ]
        menus.active = .init(id: UUID(), items: { items })
        #expect(menus.handle(.upArrow, shift: false, items: items, cursor: nil) == "b")
        #expect(menus.handle(.downArrow, shift: false, items: items, cursor: "b") == "a")
        #expect(menus.handle(.tab, shift: true, items: items, cursor: "a") == "b")
        _ = menus.handle(.escape, shift: false, items: items, cursor: "b")
        #expect(menus.active == nil && !chosen)
        menus.active = .init(id: UUID(), items: { items })
        _ = menus.handle(.return, shift: false, items: items, cursor: "b")
        #expect(chosen)
    }

    @Test func fitsBetweenTheStripAndTheSafeBottom() {
        let origin = CGRect(x: 18, y: 5, width: 50, height: 44)
        let size = CGSize(width: 390, height: 730)
        let panel = FlatMenuPlacement(origin: origin, size: size, largeText: false)
        #expect(panel.left == 18 && panel.width == 273)
        #expect(!panel.above && panel.edge > 54 && panel.height + panel.edge < size.height)
        let large = FlatMenuPlacement(origin: origin, size: size, largeText: true)
        #expect(large.left >= 12 && large.width > panel.width && large.left + large.width <= 378)
    }
}
