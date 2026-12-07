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
#endif
