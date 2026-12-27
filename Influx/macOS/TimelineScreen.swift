import SwiftUI

/// Hosts the AppKit timeline in the SwiftUI shell.
struct TimelineScreen: NSViewControllerRepresentable {
    let app: AppModel
    /// The saved view to show. A different view is a different timeline:
    /// the shell gives each its own identity, so switching makes a new one.
    let viewID: String
    /// The window's way to this timeline for the Timeline menu.
    let jumps: TimelineJumps
    /// The window's way to this timeline for the Item menu.
    let items: TimelineItems
    var menus: FlatMenus? = nil
    var viewUnread = 0
    let windowTimeline: WindowTimeline
    let sourceVisit: Int
    /// The window's Desk, where pages open.
    var desk: Desk?
    /// Whether the Desk's spine shows beside the timeline, and the row the
    /// pane's page came from.
    var showsSpine = false
    var openRowKey: String?
    /// The divider is being dragged: the rows keep their width until it stops.
    var holdsRows = false

    func makeNSViewController(context: Context) -> TimelineContainer {
        let timeline = windowTimeline.controller(for: viewID, visit: sourceVisit) {
            TimelineViewController(app: app, viewID: viewID, jumps: jumps, items: items, desk: desk)
        }
        return TimelineContainer(timeline)
    }

    func updateNSViewController(_ container: TimelineContainer, context: Context) {
        container.timeline.menus = menus
        container.timeline.setViewUnread(viewUnread)
        container.timeline.showDesk(spine: showsSpine, openRowKey: openRowKey)
        container.timeline.holdRows(holdsRows)
    }
}

/// Give every SwiftUI mount its own host. SwiftUI may remove the previous
/// host after mounting the next one, so it must never own the feed directly.
final class TimelineContainer: NSViewController {
    let timeline: TimelineViewController

    init(_ timeline: TimelineViewController) {
        self.timeline = timeline
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let content = NSView(frame: timeline.view.bounds)
        timeline.view.removeFromSuperview()
        if timeline.parent != nil { timeline.removeFromParent() }
        addChild(timeline)
        timeline.view.autoresizingMask = [.width, .height]
        content.addSubview(timeline.view)
        view = content
    }
}

/// A split view can remount its detail when a window grows. The window
/// owns one timeline through those remounts. Only a different saved view
/// or source visit, or closing the window, ends the timeline.
@MainActor
final class WindowTimeline {
    private var current: (viewID: String, visit: Int, controller: TimelineViewController)?

    func controller(for viewID: String, visit: Int, make: () -> TimelineViewController) -> TimelineViewController {
        if let current, current.viewID == viewID, current.visit == visit { return current.controller }
        current?.controller.tearDown()
        let controller = make()
        current = (viewID, visit, controller)
        return controller
    }

    isolated deinit {
        current?.controller.tearDown()
    }
}
