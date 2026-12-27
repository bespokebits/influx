import SwiftUI

/// Hosts the UIKit timeline in the SwiftUI shell.
struct TimelineScreen: UIViewControllerRepresentable {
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
    /// Whether something covers the whole timeline, as Find does. Its rows
    /// are then hidden from VoiceOver, which could otherwise reach and
    /// act on rows nobody can see.
    var isCovered = false
    var syncHoldsScrolling = false
    /// The window's Desk, where pages open while it shows a reading pane.
    var desk: Desk?
    /// Whether the Desk's spine shows beside the timeline, and the row the
    /// pane's page came from.
    var showsSpine = false
    var openRowKey: String?
    /// How wide the Desk lays out posts; nil goes by the timeline's width.
    var postWidth: Double?
    /// The divider is being dragged: the rows keep their width until it stops.
    var holdsRows = false

    func makeUIViewController(context: Context) -> TimelineViewController {
        TimelineViewController(app: app, viewID: viewID, jumps: jumps, items: items, desk: desk)
    }

    func updateUIViewController(_ controller: TimelineViewController, context: Context) {
        apply(to: controller)
    }

    /// Brings a timeline in line with what this screen says of it.
    func apply(to controller: TimelineViewController) {
        controller.menus = menus
        controller.setViewUnread(viewUnread)
        controller.holdScrollingForSync(syncHoldsScrolling)
        controller.showDesk(spine: showsSpine, openRowKey: openRowKey)
        controller.sizeRows(postWidth: postWidth, held: holdsRows)
        if controller.view.accessibilityElementsHidden != isCovered {
            controller.view.accessibilityElementsHidden = isCovered
        }
    }

    static func dismantleUIViewController(_ controller: TimelineViewController, coordinator: ()) {
        controller.tearDown()
    }
}
