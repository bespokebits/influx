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
        // Copies of a post merge. Forty sample items can make fewer rows.
        try await SyncServiceTests.eventually {
            rows = try await app.store.rows()
            return rows.contains { $0.url != nil }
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
        let columns = DeskColumns(desk: desk) { _, _ in Color.clear }
        let hosting = NSHostingView(rootView: columns)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.contentView = hosting
        func pane() -> NSView? {
            find(NSHostingView<ReadingPaneContent>.self, in: hosting)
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

    private func find<V: NSView>(_ type: V.Type, in root: NSView) -> V? {
        var views = [root]
        while let view = views.popLast() {
            if let match = view as? V { return match }
            views.append(contentsOf: view.subviews)
        }
        return nil
    }

    private func mouse(_ type: NSEvent.EventType, x: CGFloat, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 300), modifierFlags: [], timestamp: 0,
                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    /// The divider shares the window between the timeline and the page. The
    /// rows keep their width until it stops, the window keeps its size, and
    /// the next page opens as wide as the last one was left.
    @Test func draggingTheDividerResizesBothColumns() async throws {
        let app = AppModel.sample(count: 40)
        let desk = Desk(app: app)
        let hosting = NSHostingController(rootView: RootView(app: app, desk: desk))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 700),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 640, height: 700))
        window.orderFront(nil)
        defer { window.close() }
        func settle(until ready: () -> Bool) async throws {
            for _ in 0..<100 {
                window.contentView?.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(ready(), "the window did not reach the expected layout")
        }
        var rows: [TimelineRow] = []
        try await SyncServiceTests.eventually {
            rows = try await app.store.rows()
            return rows.contains { $0.url != nil }
        }
        let content = try #require(window.contentView)
        try await settle {
            self.find(TimelineScrollView.self, in: content)?.documentView != nil
        }
        let row = try #require(rows.last { $0.url != nil })
        let page = try article(row)
        let browsing = window.frame.width
        desk.window = window
        desk.show(page, rowKey: row.mergeKey)
        var lastWidth: CGFloat?
        try await settle {
            guard desk.arrangement == .desk,
                  let pane = self.find(NSHostingView<ReadingPaneContent>.self, in: content),
                  pane.frame.width > 0 else { return false }
            defer { lastWidth = pane.frame.width }
            return lastWidth == pane.frame.width
        }
        #expect(desk.arrangement == .desk)

        let feed = try #require(find(TimelineScrollView.self, in: content))
        let layout = try #require((feed.documentView as? NSCollectionView)?.collectionViewLayout as? PrecomputedLayout)
        func rowWidth() -> CGFloat? { layout.model.map { $0.frame(ofRow: 0).width } }
        let handle = try #require(find(DividerHandleView.self, in: content))
        let pane = try #require(find(NSHostingView<ReadingPaneContent>.self, in: content))
        // The handle takes the mouse over the timeline's edge and the page's.
        let middle = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        #expect(content.superview?.hitTest(middle) === handle)

        let open = window.frame
        let columns = (feed: feed.frame.width, pane: pane.frame.width)
        try await settle { rowWidth() == feed.contentSize.width }
        let rowBefore = try #require(rowWidth())
        handle.mouseDown(with: try mouse(.leftMouseDown, x: 700, in: window))
        handle.mouseDragged(with: try mouse(.leftMouseDragged, x: 650, in: window))
        handle.mouseDragged(with: try mouse(.leftMouseDragged, x: 600, in: window))
        try await settle { pane.frame.width == columns.pane + 100 && feed.frame.width == columns.feed - 100 }
        // Give an accidental, asynchronous row relayout time to arrive
        // while the mouse is still down.
        try await Task.sleep(for: .milliseconds(500))
        #expect(desk.dividerMoves)
        #expect(pane.frame.width == columns.pane + 100)
        #expect(feed.frame.width == columns.feed - 100)
        #expect(rowWidth() == rowBefore, "rows wait for the divider to stop")
        handle.mouseUp(with: try mouse(.leftMouseUp, x: 600, in: window))
        try await settle { !desk.dividerMoves && rowWidth() == feed.contentSize.width }
        #expect(!desk.dividerMoves)
        #expect(rowWidth() == feed.contentSize.width)
        #expect(window.frame == open)

        // Far past either end, both columns keep their narrowest.
        let widest = open.width - CGFloat(DeskLayout.minimumColumn), narrowest = CGFloat(DeskLayout.narrowestPane)
        let ends: [(x: CGFloat, pane: CGFloat)] = [(-3000, widest), (3000, narrowest)]
        for (x, expected) in ends {
            handle.mouseDown(with: try mouse(.leftMouseDown, x: 600, in: window))
            handle.mouseDragged(with: try mouse(.leftMouseDragged, x: x, in: window))
            handle.mouseUp(with: try mouse(.leftMouseUp, x: x, in: window))
            try await settle { pane.frame.width == expected }
            #expect(pane.frame.width == expected)
        }

        // Closing gives back the browsing width, rows included, and the
        // next page opens as wide as this one was left.
        desk.close()
        try await settle {
            window.frame.width == browsing && feed.frame.width == columns.feed && rowWidth() == feed.contentSize.width
        }
        #expect(window.frame.width == browsing)
        #expect(rowWidth() == feed.contentSize.width)
        #expect(feed.frame.width == columns.feed)
        desk.show(page, rowKey: row.mergeKey)
        try await settle {
            window.frame.width == browsing + narrowest
                && self.find(NSHostingView<ReadingPaneContent>.self, in: content)?.frame.width == narrowest
        }
        let again = try #require(find(NSHostingView<ReadingPaneContent>.self, in: content))
        #expect(again.frame.width == narrowest)
        #expect(window.frame.width == browsing + narrowest)
    }

    /// With no room to grow, the page covers the timeline, and its edge
    /// drags as well.
    @Test func draggingTheEdgeOfAPageOverTheTimeline() async throws {
        let (controller, original, desk, row) = try await timeline(spine: false)
        defer {
            controller.tearDown()
            original.contentViewController = nil
        }
        let hosting = NSHostingView(rootView: DeskColumns(desk: desk) { _, _ in Color.clear })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.contentView = hosting
        // Without its window the Desk can't make room, as in full screen.
        desk.window = nil
        desk.show(try article(row), rowKey: row.mergeKey)
        try await SyncServiceTests.eventually {
            hosting.layoutSubtreeIfNeeded()
            return self.find(NSHostingView<ReadingPaneContent>.self, in: hosting)?.frame.width == 640
                && self.find(DividerHandleView.self, in: hosting) != nil
        }
        #expect(desk.arrangement == .folded)
        let pane = try #require(find(NSHostingView<ReadingPaneContent>.self, in: hosting))
        let handle = try #require(find(DividerHandleView.self, in: hosting))
        #expect(pane.frame.width == 640)
        handle.mouseDown(with: try mouse(.leftMouseDown, x: 460, in: window))
        handle.mouseDragged(with: try mouse(.leftMouseDragged, x: 260, in: window))
        handle.mouseUp(with: try mouse(.leftMouseUp, x: 260, in: window))
        try await SyncServiceTests.eventually {
            hosting.layoutSubtreeIfNeeded()
            return pane.frame.width == 840
        }
        #expect(pane.frame.width == 840)
        #expect(desk.overlayWidth == 840)
        #expect(desk.paneWidth == nil, "the width beside the timeline is its own")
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
