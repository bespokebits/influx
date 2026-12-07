#if os(macOS)
import AppKit
import InfluxKit
import Testing
@testable import Influx

// On the Mac the Reader is a panel inside the main window, not a sheet: a
// sheet is a second window, and dragging it moved both windows in jumps.
// Closing the article closes the panel.
@MainActor
@Test func theMacReaderOpensAsAPanelInTheMainWindowAndClosesWithItsArticle() throws {
    let app = AppModel.sample(count: 20)
    let controller = TimelineViewController(app: app, viewID: "all", jumps: TimelineJumps(), items: TimelineItems())
    defer { controller.tearDown() }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 900),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: true)
    window.contentViewController = controller
    window.setContentSize(NSSize(width: 1400, height: 900))
    let timelineWidth = controller.scrollView.frame.width

    let url = try #require(URL(string: "https://example.com/coast-path"))
    let first = ReaderDestination.article(ArticleDestination(
        card: Item.LinkCard(url: url.absoluteString, site: "example.com", title: "Walking the coast path in winter"), url: url))
    controller.openReader(first)

    #expect(controller.presentedViewControllers?.isEmpty ?? true)
    let panel = try #require(controller.reader)
    #expect(panel.window === window)
    #expect(panel.frame.width <= ReaderPanel.width)
    // The panel goes over the timeline, which keeps its width.
    #expect(controller.scrollView.frame.width == timelineWidth)

    // Another article shows in the open panel.
    let other = try #require(URL(string: "https://example.com/harbour"))
    let second = ReaderDestination.article(ArticleDestination(
        card: Item.LinkCard(url: other.absoluteString, site: "example.com", title: "The harbour at low tide"), url: other))
    controller.openReader(second)
    #expect(controller.reader === panel)
    #expect(panel.root == second)

    // The article it shows, opened again, closes it, as Close and Esc do,
    // even when what is known about it changed in between.
    let secondAgain = ReaderDestination.article(ArticleDestination(
        card: Item.LinkCard(url: other.absoluteString, site: "example.com", title: "The harbour at low tide, updated"), url: other))
    controller.openReader(secondAgain)
    #expect(controller.reader == nil)
}

// A window too narrow for the panel grows when the panel opens. Closing the
// panel gives the window back the size it had before, with its top edge in
// place. A window the reader resized in between still gets its width back,
// and keeps the height they gave it.
@MainActor
@Test func closingTheMacReaderGivesTheWindowBackItsSize() async throws {
    let (controller, window) = narrowWindow()
    defer { controller.tearDown() }
    let before = window.frame
    controller.openReader(sampleArticle())
    #expect(controller.sizeBeforeReader == before.size)

    // Grown as AppKit grows a window for its content: wider, and taller if
    // anything pushed it, with its top-left corner in place.
    window.setFrame(NSRect(x: before.minX, y: before.maxY - 760, width: 1300, height: 760), display: false)
    let panel = try #require(controller.reader)
    controller.closeReader(animated: false)
    try await waitUntilGone(panel)

    #expect(window.frame == before)
    #expect(controller.sizeBeforeReader == nil)
}

@MainActor
@Test func aWindowResizedWhileTheMacReaderIsOpenGetsItsWidthBackAndKeepsItsHeight() async throws {
    let (controller, window) = narrowWindow()
    defer { controller.tearDown() }
    let before = window.frame
    controller.openReader(sampleArticle())

    // The reader drags the window's edge, wider and taller.
    NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: window)
    window.setFrame(NSRect(x: before.minX, y: before.maxY - 820, width: 1500, height: 820), display: false)
    let panel = try #require(controller.reader)
    controller.closeReader(animated: false)
    try await waitUntilGone(panel)

    #expect(window.frame == NSRect(x: before.minX, y: before.maxY - 820, width: before.width, height: 820))
}

// The panel's leading edge drags it wider or narrower, between the
// narrowest a Reader page lays out at and its share of the window, so a
// drag never pushes the window wider.
@MainActor
@Test func draggingTheMacReaderEdgeResizesItInsideTheWindow() throws {
    let app = AppModel.sample(count: 20)
    let controller = TimelineViewController(app: app, viewID: "all", jumps: TimelineJumps(), items: TimelineItems())
    defer { controller.tearDown() }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 900),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: true)
    window.contentViewController = controller
    window.setContentSize(NSSize(width: 1400, height: 900))
    let frame = window.frame
    controller.openReader(sampleArticle())
    let panel = try #require(controller.reader)

    panel.setWidth(600)
    controller.view.layoutSubtreeIfNeeded()
    #expect(panel.frame.width == 600)

    panel.setWidth(100)
    controller.view.layoutSubtreeIfNeeded()
    #expect(panel.frame.width == ReaderPanel.minWidth)

    panel.setWidth(5000)
    controller.view.layoutSubtreeIfNeeded()
    #expect(panel.frame.width == (controller.view.bounds.width * ReaderPanel.maxShare).rounded(.down))
    #expect(window.frame == frame)
}

@MainActor
private func narrowWindow() -> (TimelineViewController, NSWindow) {
    let app = AppModel.sample(count: 20)
    let controller = TimelineViewController(app: app, viewID: "all", jumps: TimelineJumps(), items: TimelineItems())
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 700),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: true)
    window.contentViewController = controller
    window.setContentSize(NSSize(width: 900, height: 700))
    return (controller, window)
}

private func sampleArticle() -> ReaderDestination {
    let url = URL(string: "https://example.com/coast-path")!
    return .article(ArticleDestination(
        card: Item.LinkCard(url: url.absoluteString, site: "example.com", title: "Walking the coast path in winter"), url: url))
}

/// The panel leaves its superview once its slide out ends.
@MainActor
private func waitUntilGone(_ panel: ReaderPanel) async throws {
    for _ in 0..<100 where panel.superview != nil {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(panel.superview == nil)
}
#endif
