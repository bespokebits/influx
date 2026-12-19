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

    /// On iPad only the posts are centred. Use the same measure before
    /// and after selection so their finished bitmaps can move intact.
    public static func postWidth(in width: Double) -> Double {
        guard width >= narrowestOpenPane else { return min(width, 600) }
        return min(600, max(minimumColumn, width - 380))
    }

    public static func slideOverWidth(in width: Double) -> Double {
        min(width, min(max(width - 64, narrowestPane), 640))
    }

    /// Grow to the right, shifting left only as far as the display requires.
    /// If a useful reader won't fit, leave the window alone and overlay it.
    public static func expandedFrame(_ frame: CGRect, visible: CGRect) -> CGRect? {
        let extra = min(610, visible.width - frame.width)
        guard extra >= narrowestPane else { return nil }
        var result = frame
        result.size.width += extra
        result.origin.x = max(visible.minX, min(frame.minX, visible.maxX - result.width))
        return result
    }
}
