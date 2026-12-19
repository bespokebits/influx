#if os(macOS)
import AppKit
import InfluxKit
import SwiftUI
import Testing
@testable import Influx

// On the Mac a row opens in the Desk's reading pane (ADR 0059), with room
// added for the page only while it is open.
@MainActor
@Suite(.serialized) struct DeskPane {
    private func timeline(spine: Bool) async throws -> (TimelineViewController, NSWindow, Desk, TimelineRow) {
        let app = AppModel.sample(count: 40)
        let desk = Desk(app: app)
        desk.arrangement = spine ? .desk : .folded
        let controller = TimelineViewController(app: app, viewID: "all", jumps: TimelineJumps(), items: TimelineItems(), desk: desk)
        let width = 520.0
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

    @Test func selectionExpandsOnceAndBothWaysOfClosingRestoreTheWindow() async throws {
        let (controller, window, desk, row) = try await timeline(spine: true)
        defer { controller.tearDown() }
        let frame = window.frame
        let visible = try #require(window.screen?.visibleFrame)
        let expanded = try #require(DeskLayout.expandedFrame(frame, visible: visible))

        let page = try article(row)
        controller.openReader(page, from: row)
        #expect(desk.open == page)
        #expect(desk.openRowKey == row.mergeKey)
        #expect(controller.presentedViewControllers?.isEmpty ?? true)
        #expect(window.frame.width == expanded.width)
        let other = ReaderDestination.article(ArticleDestination(row: row, url: try #require(URL(string: "https://example.org/next"))))
        controller.openReader(other, from: row)
        #expect(desk.open == other)
        #expect(window.frame.width == expanded.width)

        // The same page again closes it, as Esc does.
        controller.openReader(other, from: row)
        #expect(desk.open == nil)
        #expect(window.frame.width == frame.width)
        controller.openReader(page, from: row)
        controller.cancelOperation(nil)
        #expect(desk.open == nil)
        #expect(window.frame.width == frame.width)
    }

    /// Report full screen without taking over the test machine's display.
    private final class TestWindow: NSWindow {
        var inFullScreen = false
        override var styleMask: NSWindow.StyleMask {
            get { inFullScreen ? super.styleMask.union(.fullScreen) : super.styleMask }
            set { super.styleMask = newValue }
        }
    }

    @Test(arguments: [false, true])
    func closingInFullScreenPreservesTheBrowsingWidth(reopen: Bool) async throws {
        let (controller, other, desk, row) = try await timeline(spine: false)
        defer { controller.tearDown() }
        let window = TestWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 650),
                                styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        desk.window = window
        let page = try article(row)
        let before = window.frame
        desk.show(page, rowKey: row.mergeKey)
        let expanded = window.frame
        #expect(expanded.width > before.width)
        window.inFullScreen = true
        desk.close()
        #expect(window.frame == expanded)
        #expect(desk.extraWidth == 0)
        if reopen { desk.show(page, rowKey: row.mergeKey) }

        window.inFullScreen = false
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: other)
        #expect(window.frame == expanded)
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
        if reopen {
            #expect(window.frame == expanded)
            #expect(desk.extraWidth == expanded.width - before.width)
            desk.close()
        }
        #expect(window.frame.width == before.width)
        #expect(desk.extraWidth == 0)
    }

    @Test func hidingTheMarkerKeepsTheRowsWidth() async throws {
        let (controller, window, _, _) = try await timeline(spine: true)
        defer { controller.tearDown() }
        let rowWidth = controller.scrollView.contentSize.width
        #expect(controller.scrollView.frame.width == window.contentView?.bounds.width)
        controller.showDesk(spine: false, openRowKey: nil)
        controller.view.layoutSubtreeIfNeeded()
        #expect(controller.scrollView.contentSize.width == rowWidth)
        #expect(controller.spine.isHidden)
    }

    /// Crossing the fold keeps the very same pane, so the pages pushed in
    /// it and where they were scrolled to survive a window resized past it.
    @Test func crossingTheFoldKeepsThePane() async throws {
        let (controller, original, desk, row) = try await timeline(spine: false)
        defer {
            controller.tearDown()
            original.contentViewController = nil
        }
        let columns = DeskColumns(desk: desk) { _ in Color.clear }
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
        try await resize(520)
        #expect(pane() == nil)
        desk.window = window
        desk.show(try article(row), rowKey: row.mergeKey)
        let expanded = window.frame.width
        try await resize(expanded)
        #expect(desk.arrangement == .desk)
        let wide = try #require(pane())

        try await resize(700)
        #expect(desk.arrangement == .folded)
        #expect(pane() === wide)

        try await resize(expanded)
        #expect(desk.arrangement == .desk)
        #expect(pane() === wide)
        desk.close()
        #expect(window.frame.width == 520)
        try await Task.sleep(for: .milliseconds(400))
        hosting.layoutSubtreeIfNeeded()
        #expect(pane() == nil)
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
