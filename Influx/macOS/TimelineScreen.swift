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
    /// The window's Desk, where pages open.
    var desk: Desk?
    /// Whether the Desk's spine shows beside the timeline, and the row the
    /// pane's page came from.
    var showsSpine = false
    var openRowKey: String?

    func makeNSViewController(context: Context) -> TimelineViewController {
        TimelineViewController(app: app, viewID: viewID, jumps: jumps, items: items, desk: desk)
    }

    func updateNSViewController(_ controller: TimelineViewController, context: Context) {
        controller.showDesk(spine: showsSpine, openRowKey: openRowKey)
    }

    static func dismantleNSViewController(_ controller: TimelineViewController, coordinator: ()) {
        controller.tearDown()
    }
}
