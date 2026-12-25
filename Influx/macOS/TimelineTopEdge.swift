// Where the Mac's timeline meets the window's toolbar. The bar is the same
// paper as the posts, so a post scrolling under it was cut off mid-line with
// nothing to say why. Its last points now fade into the bar. iPhone and iPad
// draw the bar themselves and keep the hairline under it.
import AppKit
import SwiftUI

final class TimelineTopEdge: NSView {
    enum Style {
        /// Posts dissolve into the bar.
        case fade
        /// A hairline under the bar, as on iPhone and iPad.
        case line
    }

    /// Shorter than a line of post text, so what it covers stays readable,
    /// and than the space above a row, so the first post at rest is clear of
    /// it. The view never has to follow the scroll.
    static let height: CGFloat = 14

    /// How much paper covers the posts, from the bar down: eased at both
    /// ends, so neither end of the fade shows as an edge.
    private static let cover: [(at: CGFloat, alpha: CGFloat)] = [
        (0, 1), (0.2, 0.97), (0.4, 0.77), (0.6, 0.42), (0.78, 0.15), (0.92, 0.03), (1, 0),
    ]

    /// Set by tests; nil follows the reader's accessibility settings.
    var forcedStyle: Style? {
        didSet { needsDisplay = true }
    }

    /// Reduce Transparency and Increase Contrast get the line: a fade is
    /// see-through and soft, which is what they turn off.
    var style: Style {
        if let forcedStyle { return forcedStyle }
        let workspace = NSWorkspace.shared
        return workspace.accessibilityDisplayShouldReduceTransparency || workspace.accessibilityDisplayShouldIncreaseContrast
            ? .line : .fade
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // A gradient drawn between two points fills whatever clip it is given.
        clipsToBounds = true
        setAccessibilityElement(false)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func displayOptionsChanged() { needsDisplay = true }

    /// Clicks and scrolls go to the posts under it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        switch style {
        case .fade:
            let colors = Self.cover.map { Broadsheet.paper.withAlphaComponent($0.alpha) }
            NSGradient(colors: colors, atLocations: Self.cover.map { $0.at }, colorSpace: .sRGB)?
                .draw(from: NSPoint(x: 0, y: bounds.maxY), to: NSPoint(x: 0, y: bounds.minY), options: [])
        case .line:
            // The palette's rule is too faint for a reader who asked for contrast.
            let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            (contrast ? Broadsheet.ink2 : Broadsheet.rule).setFill()
            NSRect(x: bounds.minX, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
        }
    }
}

/// The same edge over Find's matches, which stand in for the timeline under
/// the same bar.
struct TimelineTopEdgeView: NSViewRepresentable {
    func makeNSView(context: Context) -> TimelineTopEdge { TimelineTopEdge() }
    func updateNSView(_ edge: TimelineTopEdge, context: Context) {}
}
