// A timeline cell. It shows the row's finished bitmap and draws nothing
// itself.
import UIKit
import InfluxKit

final class TimelineCell: UICollectionViewCell {
    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = Broadsheet.paper
        contentView.layer.contentsGravity = .resize
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Extend the bitmap's hairline through the margins of a centred feed.
    /// The cell itself stays narrow for VoiceOver and hit testing.
    private var fullRule: UIView?

    override func apply(_ layoutAttributes: UICollectionViewLayoutAttributes) {
        super.apply(layoutAttributes)
        let frame = layoutAttributes.frame
        guard frame.minX > 0 || frame.width >= DeskLayout.narrowestDesk else {
            fullRule?.isHidden = true
            return
        }
        if fullRule == nil {
            clipsToBounds = false
            let rule = UIView()
            rule.isUserInteractionEnabled = false
            rule.backgroundColor = Broadsheet.rule
            addSubview(rule)
            fullRule = rule
        }
        let hairline = 1 / max(1, traitCollection.displayScale)
        fullRule?.isHidden = false
        fullRule?.frame = CGRect(x: -frame.minX, y: frame.height - hairline,
                                 width: frame.width + 2 * frame.minX, height: hairline)
    }

    /// Builds the VoiceOver text when it's read, not when the cell is shown.
    private var label: (() -> NSAttributedString)?
    /// The same for the row's actions.
    private var actions: (() -> [UIAccessibilityCustomAction])?

    override var accessibilityLabel: String? {
        get { label?().string }
        set {}
    }

    override var accessibilityAttributedLabel: NSAttributedString? {
        get { label?() }
        set {}
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get { actions?() }
        set {}
    }

    func show(_ image: CGImage?, scale: CGFloat, label: @escaping () -> NSAttributedString,
              actions: @escaping () -> [UIAccessibilityCustomAction] = { [] }) {
        self.label = label
        self.actions = actions
        contentView.layer.contentsScale = scale
        contentView.layer.contents = image
    }

    // Heights are final before display; never let the cell resize itself.
    override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        layoutAttributes
    }
}
