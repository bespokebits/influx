// A timeline row on macOS. It shows the row's finished bitmap and
// draws nothing itself.
import AppKit

final class TimelineItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("TimelineItem")

    override func loadView() {
        view = RowView()
    }

    func show(_ image: CGImage?, label: @escaping () -> NSAttributedString, actions: @escaping () -> [NSAccessibilityCustomAction] = { [] }) {
        (view as? RowView)?.image = image
        (view as? RowView)?.label = label
        (view as? RowView)?.actions = actions
    }
}

private final class RowView: NSView {
    var image: CGImage? {
        didSet { needsDisplay = true }
    }
    /// The row's VoiceOver text and actions, built only when asked for.
    var label: () -> NSAttributedString = { NSAttributedString(string: "") }
    var actions: () -> [NSAccessibilityCustomAction] = { [] }

    override func accessibilityLabel() -> String? {
        label().string
    }

    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        let value = label()
        guard range.location >= 0, range.location <= value.length,
              range.length >= 0, range.length <= value.length - range.location else { return nil }
        return value.attributedSubstring(from: range)
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        actions()
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.contents = image
        layer?.contentsGravity = .resize
        layer?.contentsScale = window?.backingScaleFactor ?? 2
        layer?.backgroundColor = Broadsheet.paper.cgColor
    }
}
