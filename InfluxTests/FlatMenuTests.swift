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

    @Test func deskOpensTheSameSingleAccountChooser() {
        var opened: [LibrarySheet] = []
        let rows = addMenuItems { opened.append($0) }
        for row in rows { row.action() }
        #expect(opened == [.newView, .chooseAccount, .addFeed])
    }

    @Test func menuThatFitsOnScreenShowsItsLastRowEvenWhenNeitherSideFits() {
        let size = CGSize(width: 430, height: 839)
        let height: CGFloat = 12 * 44 + 12
        for y: CGFloat in [330, 520] {
            let button = CGRect(x: 20, y: y, width: 90, height: 36)
            let panel = FlatMenuPlacement(origin: button, size: size, largeText: false, contentHeight: height)
            #expect(panel.height >= height)
            let start = panel.above ? panel.edge - height : panel.edge
            #expect(start >= 12 && start + height <= size.height - 12)
        }
        let strip = CGRect(x: 18, y: 5, width: 50, height: 44)
        for menuHeight: CGFloat in [800, 1400] {
            let panel = FlatMenuPlacement(origin: strip, size: size, largeText: true, contentHeight: menuHeight)
            #expect(panel.edge == strip.maxY + 8 && panel.height < menuHeight)
        }
    }

    @Test func removalOnlyAsksForConfirmationForTheChosenFeed() throws {
        let actions = FeedActions()
        let feed = try #require(SeedFeed.sources.first { $0.kind == .rss })
        let items = actions.items(for: feed)
        #expect(items.map(\.destructive) == [false, true])
        items.first?.action()
        #expect(actions.editing?.id == feed.id && actions.removing == nil)
        actions.editing = nil
        items.last?.action()
        #expect(actions.removing?.id == feed.id && actions.editing == nil)
    }

    @Test func aBottomCornerButtonOpensAboveAndInsideTheWindow() {
        let origin = CGRect(x: 790, y: 550, width: 40, height: 40)
        let panel = FlatMenuPlacement(origin: origin, size: CGSize(width: 840, height: 600), largeText: false)
        #expect(panel.above && panel.edge < origin.minY)
        #expect(panel.left + panel.width <= 828 && panel.edge - panel.height >= 12)
    }

    @Test func onlyTheOpenerCanPositionTheSyncPanel() throws {
        let menus = FlatMenus()
        let sync = Sync(store: try InfluxStore.inMemory(), containerID: "test")
        let id = UUID()
        let ring = CGRect(x: 920, y: 16, width: 44, height: 44)
        menus.active = .init(id: id, items: { [] }, sync: sync)
        menus.position(id, in: ring)
        menus.position(UUID(), in: CGRect(x: 12, y: 18, width: 80, height: 44))
        #expect(menus.active?.origin == ring)
        #expect(menus.active?.sync === sync)
        menus.close()
        menus.position(id, in: ring)
        #expect(menus.active == nil)
    }

    @Test func aPostMenuKeepsItsRowActionsAndOrder() async throws {
        let store = try InfluxStore.inMemory()
        try await SeedFeed.load(into: store, count: 20)
        let all = try await store.rows()
        let row = try #require(all.first { $0.kind == .post })
        var performed: [ItemAction] = []
        let menus = FlatMenus()
        let point = CGPoint(x: 85, y: 210)
        menus.showActions(for: row, at: point) { performed.append($0) }
        let panel = try #require(menus.active)
        let rows = panel.items()
        let actions = ItemAction.available(for: row)
        #expect(panel.timelinePoint == point)
        menus.position(panel.id, in: CGRect(x: 220, y: 62, width: 640, height: 700))
        #expect(menus.active?.origin?.origin == CGPoint(x: 305, y: 272))
        #expect(rows.map(\.title) == actions.map { $0.title(for: row) })
        #expect(rows.filter(\.startsSection).count == ItemAction.grouped(actions).count - 1)
        for item in rows { item.action() }
        #expect(performed == actions)
    }
}
