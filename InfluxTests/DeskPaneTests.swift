#if os(macOS)
import AppKit
import InfluxKit
import SwiftUI
import Testing
@testable import Influx

// On the Mac a row opens in the Desk's reading pane (ADR 0059), never in a
// sheet or a panel over the timeline. The window keeps its size, the rows
// keep their width, and the spine's bar sits level with the open row.
@MainActor
@Suite(.serialized) struct DeskPane {
    private func timeline(spine: Bool) async throws -> (TimelineViewController, NSWindow, Desk, TimelineRow) {
        let app = AppModel.sample(count: 40)
        let desk = Desk(app: app)
        desk.arrangement = spine ? .desk : .folded
        let controller = TimelineViewController(app: app, viewID: "all", jumps: TimelineJumps(), items: TimelineItems(), desk: desk)
        let width = DeskLayout.timelineWidth + (spine ? DeskLayout.spineWidth : 0)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 900),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.contentViewController = controller
        window.setContentSize(NSSize(width: width, height: 900))
        controller.showDesk(spine: spine, openRowKey: nil)
        controller.view.layoutSubtreeIfNeeded()
        var rows: [TimelineRow] = []
        for _ in 0..<100 where rows.count < 40 {
            rows = try await app.store.rows()
            try await Task.sleep(for: .milliseconds(50))
        }
        let row = try #require(rows.last { $0.url != nil })
        return (controller, window, desk, row)
    }

    private func article(_ row: TimelineRow) throws -> ReaderDestination {
        .article(ArticleDestination(row: row, url: try #require(URL(string: row.url ?? ""))))
    }

    @Test func aRowOpensInThePaneAndTheWindowKeepsItsSize() async throws {
        let (controller, window, desk, row) = try await timeline(spine: true)
        defer { controller.tearDown() }
        let frame = window.frame
        #expect(abs(controller.scrollView.frame.width - DeskLayout.timelineWidth) < 0.5)

        let page = try article(row)
        controller.openReader(page, from: row)
        #expect(desk.open == page)
        #expect(desk.openRowKey == row.mergeKey)
        #expect(controller.presentedViewControllers?.isEmpty ?? true)
        #expect(window.frame == frame)
        #expect(abs(controller.scrollView.frame.width - DeskLayout.timelineWidth) < 0.5)

        // The same page again goes back to the articles ahead, as Esc does.
        controller.openReader(page, from: row)
        #expect(desk.open == nil)
        controller.openReader(page, from: row)
        controller.cancelOperation(nil)
        #expect(desk.open == nil)
    }

    /// Folding the pane hides the spine and gives its width back to the
    /// window, not to the rows: they keep their width, so nothing is laid
    /// out again.
    @Test func foldingThePaneKeepsTheRowsWidth() async throws {
        let (controller, window, _, _) = try await timeline(spine: true)
        defer { controller.tearDown() }
        let rowWidth = controller.scrollView.contentSize.width
        window.setContentSize(NSSize(width: DeskLayout.timelineWidth, height: 900))
        controller.showDesk(spine: false, openRowKey: nil)
        controller.view.layoutSubtreeIfNeeded()
        #expect(controller.scrollView.contentSize.width == rowWidth)
        #expect(controller.spine.isHidden)
    }

    /// Crossing the fold keeps the very same pane, so the pages pushed in
    /// it and where they were scrolled to survive a window resized past it.
    @Test func crossingTheFoldKeepsThePane() async throws {
        let app = AppModel.sample(count: 4)
        let desk = Desk(app: app)
        let columns = DeskColumns(desk: desk, viewName: "All") { _ in Color.clear }
        let hosting = NSHostingView(rootView: columns)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.contentView = hosting
        func pane() -> NSView? {
            var views: [NSView] = [hosting]
            while let view = views.popLast() {
                if view is NSHostingView<ReadingPaneContent> { return view }
                views.append(contentsOf: view.subviews)
            }
            return nil
        }
        func resize(_ width: Double) async throws {
            window.setContentSize(NSSize(width: width, height: 800))
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            hosting.layoutSubtreeIfNeeded()
        }
        try await resize(1100)
        #expect(desk.arrangement == .desk)
        let wide = try #require(pane())

        try await resize(700)
        #expect(desk.arrangement == .folded)
        #expect(pane() === wide)

        try await resize(1100)
        #expect(desk.arrangement == .desk)
        #expect(pane() === wide)
    }

    @Test func theSpinesBarSitsLevelWithTheOpenRow() async throws {
        let (controller, _, desk, row) = try await timeline(spine: true)
        defer { controller.tearDown() }
        controller.openReader(try article(row), from: row)
        var bar: NSRect?
        for _ in 0..<100 where bar == nil {
            controller.showDesk(spine: true, openRowKey: desk.openRowKey)
            bar = controller.spine.barFrame
            try await Task.sleep(for: .milliseconds(50))
        }
        let marked = try #require(bar)
        #expect(marked.height > 0)
        #expect(!controller.openWash.isHidden)
        #expect(controller.openWash.frame.height == marked.height)

        // Closing the page takes the bar and the wash away.
        desk.close()
        controller.showDesk(spine: true, openRowKey: desk.openRowKey)
        #expect(controller.spine.barFrame == nil)
        #expect(controller.openWash.isHidden)
    }
}
#endif
