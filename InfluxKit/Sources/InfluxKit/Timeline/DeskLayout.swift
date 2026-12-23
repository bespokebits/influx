import Foundation

/// Geometry of the space remaining after the optional sidebar (ADR 0059).
public enum DeskLayout {
    public enum Arrangement: Sendable, Hashable {
        case phone
        /// An open page covers the timeline, leaving a strip to tap back to.
        case folded
        case desk
    }

    public static let sidebarWidth = 252.0
    public static let narrowestDesk = 500.0
    public static let narrowestPane = 360.0
    public static let minimumColumn = 440.0
    public static let narrowestOpenPane = minimumColumn + narrowestPane

    public static func arrangement(width: Double) -> Arrangement {
        if width < narrowestDesk { return .phone }
        return width < narrowestOpenPane ? .folded : .desk
    }

    /// The pane's width beside the timeline: where the reader left the
    /// divider (`chosen`), or `standard` until they move it. Neither column
    /// goes below its narrowest. Nil when the pane has no room of its own
    /// and has to cover the timeline.
    public static func paneWidth(in width: Double, chosen: Double?, standard: Double) -> Double? {
        let most = width - minimumColumn
        guard min(standard, most) >= narrowestPane else { return nil }
        return min(max(chosen ?? standard, narrowestPane), most)
    }

    /// On iPad only the posts are centred. Use the same measure before
    /// and after selection so their finished bitmaps can move intact: once
    /// the reader has moved the divider, the timeline's column beside a pane
    /// that is `chosen` wide.
    public static func postWidth(in width: Double, chosen: Double? = nil) -> Double {
        guard width >= narrowestOpenPane else { return min(width, 600) }
        let standard = min(600, max(minimumColumn, width - 380))
        guard let chosen, let pane = paneWidth(in: width, chosen: chosen, standard: width - standard) else { return standard }
        return width - pane
    }

    /// The pane's width over the timeline. A strip of the timeline stays
    /// in reach to tap back to, wherever the reader left the pane's edge.
    public static func slideOverWidth(in width: Double, chosen: Double? = nil) -> Double {
        min(width, max(min(chosen ?? 640, width - 64), narrowestPane))
    }

    /// The room a window makes for the pane until the reader moves the divider.
    public static let standardExpansion = 610.0

    /// Grow to the right, shifting left only as far as the display requires.
    /// If a useful reader won't fit, leave the window alone and overlay it.
    public static func expandedFrame(_ frame: CGRect, visible: CGRect, by room: Double = standardExpansion) -> CGRect? {
        let extra = min(room, visible.width - frame.width)
        guard extra >= narrowestPane else { return nil }
        var result = frame
        result.size.width += extra
        result.origin.x = max(visible.minX, min(frame.minX, visible.maxX - result.width))
        return result
    }
}
