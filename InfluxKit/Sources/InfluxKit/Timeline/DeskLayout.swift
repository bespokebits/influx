import Foundation

/// What a window shows, from its width alone (ADR 0059). iPad and Mac use
/// the same rule, so a change to it reaches both; the iPhone is always
/// narrower than the Desk.
public enum DeskLayout {
    /// What the window shows beside the sidebar.
    public enum Arrangement: Sendable, Hashable {
        /// The iPhone layout: the timeline across the window, the Reader in
        /// a sheet.
        case phone
        /// The timeline, with the reading pane folded to a tab on the
        /// trailing edge that slides the pane over the timeline.
        case folded
        /// The timeline, the spine and the reading pane side by side.
        case desk
    }

    /// The timeline's width wherever the Desk shows. It never changes with
    /// the pane or the sidebar, so neither lays a row out again.
    public static let timelineWidth = 440.0
    /// The soft gutter between the timeline and the pane.
    public static let spineWidth = 18.0
    /// The narrowest the reading pane gets beside the timeline.
    public static let narrowestPane = 360.0
    /// The folded pane's tab on the trailing edge.
    public static let tabWidth = 34.0
    /// The sidebar, with the inset around its card.
    public static let sidebarWidth = 252.0
    /// Below this the iPhone layout shows.
    public static let narrowestDesk = 500.0
    /// From this window width the sidebar sits beside the timeline; below
    /// it the sidebar slides over from the leading edge when asked for.
    public static let sidebarBesideFrom = 1_200.0

    /// The narrowest width that shows the pane beside the timeline.
    public static var narrowestOpenPane: Double { timelineWidth + spineWidth + narrowestPane }

    /// What a space `width` points wide shows: the window's width less the
    /// sidebar's, when the sidebar sits beside.
    public static func arrangement(width: Double) -> Arrangement {
        if width < narrowestDesk { return .phone }
        if width < narrowestOpenPane { return .folded }
        return .desk
    }

    /// Whether the sidebar can sit beside the rest in a window `width`
    /// points wide.
    public static func sidebarFitsBeside(windowWidth width: Double) -> Bool {
        width >= sidebarBesideFrom
    }

    /// The reading pane's width beside the timeline, in a space `width`
    /// points wide that shows the Desk.
    public static func paneWidth(in width: Double) -> Double {
        max(narrowestPane, width - timelineWidth - spineWidth)
    }

    /// The pane's width when it slides over a folded timeline: most of the
    /// space, leaving a strip of the timeline to tap back to.
    public static func slideOverWidth(in width: Double) -> Double {
        min(max(width - 64, narrowestPane), 640)
    }
}
