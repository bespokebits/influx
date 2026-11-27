// Full-screen pinch-to-zoom image view for iOS. Backed by UIScrollView so
// pinching, panning with inertia, rubber-banding and double-tap zoom behave
// natively without SwiftUI gesture fights.
import SwiftUI
import UIKit
import InfluxKit

/// Loads a full-resolution decoded image through `MediaImages` and displays it
/// in a zoomable scroll view.
struct ZoomableImageView: View {
    let media: Item.Media
    var close: () -> Void
    @State private var image: CGImage?

    init(media: Item.Media, close: @escaping () -> Void) {
        self.media = media
        self.close = close
        _image = State(initialValue: Self.request(for: media).flatMap { MediaImages.shared.image(for: $0) })
    }

    private var aspect: CGFloat {
        if let image, image.height > 0 {
            return CGFloat(image.width) / CGFloat(image.height)
        }
        return CGFloat(media.aspect)
    }

    var body: some View {
        ZoomableImageRepresentable(
            image: image,
            aspect: aspect,
            accessibilityLabel: media.altText ?? (media.kind == .image ? "Image" : "Video"),
            onClose: close
        )
        .task(id: media.url) {
            guard let request = Self.request(for: media) else { return }
            if let cached = MediaImages.shared.image(for: request) {
                image = cached
                return
            }
            image = nil
            if await MediaImages.shared.load(request) {
                image = MediaImages.shared.image(for: request)
            }
        }
    }

    /// Decoded at the image's own size (within the decode budget), so text in
    /// a screenshot stays sharp at full screen and when zoomed in.
    static func request(for media: Item.Media) -> MediaRequest? {
        guard let url = media.kind == .image ? media.url : media.previewURL else { return nil }
        let pixels = MediaGrid.largestDecode(pixelWidth: media.width, pixelHeight: media.height)
        return MediaRequest(url: url, pixels: pixels)
    }
}

private struct ZoomableImageRepresentable: UIViewRepresentable {
    let image: CGImage?
    let aspect: CGFloat
    let accessibilityLabel: String
    let onClose: () -> Void

    func makeUIView(context: Context) -> ZoomableImageScrollView {
        let view = ZoomableImageScrollView()
        view.configure(image: image, aspect: aspect, accessibilityLabel: accessibilityLabel, onClose: onClose)
        return view
    }

    func updateUIView(_ view: ZoomableImageScrollView, context: Context) {
        view.configure(image: image, aspect: aspect, accessibilityLabel: accessibilityLabel, onClose: onClose)
    }
}

/// A `UIScrollView` that fits one image to its bounds at 1x and supports
/// pinch-to-zoom, panning, double-tap zoom and single-tap dismissal when
/// zoomed out.
final class ZoomableImageScrollView: UIScrollView, UIScrollViewDelegate {
    let imageView = UIImageView()
    var onClose: (() -> Void)?

    private var displayedImage: CGImage?
    private var currentAspect: CGFloat = 1
    private var lastViewportSize: CGSize = .zero
    private var needsBaseLayout = true

    private(set) var singleTapRecognizer: UITapGestureRecognizer!
    private(set) var doubleTapRecognizer: UITapGestureRecognizer!

    var isZoomed: Bool {
        zoomScale > minimumZoomScale + 0.01
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        backgroundColor = .clear
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        bouncesZoom = true
        decelerationRate = .fast
        contentInsetAdjustmentBehavior = .never
        accessibilityIdentifier = "image-viewer-scroll"

        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = Broadsheet.wash
        imageView.isAccessibilityElement = true
        imageView.accessibilityTraits = .image
        imageView.accessibilityIdentifier = "image-viewer-image"
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        doubleTapRecognizer = doubleTap

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        addGestureRecognizer(singleTap)
        singleTapRecognizer = singleTap
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(image: CGImage?, aspect: CGFloat, accessibilityLabel: String, onClose: @escaping () -> Void) {
        self.onClose = onClose
        imageView.accessibilityLabel = accessibilityLabel

        let validAspect = aspect > 0 ? aspect : 1
        let imageChanged = image !== displayedImage
        let aspectChanged = abs(validAspect - currentAspect) > 0.0001
        guard imageChanged || aspectChanged else { return }

        displayedImage = image
        currentAspect = validAspect
        if let image {
            let scale = max(traitCollection.displayScale, 1)
            imageView.image = UIImage(cgImage: image, scale: scale, orientation: .up)
        } else {
            imageView.image = nil
        }
        needsBaseLayout = true
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        // UIScrollView calls layoutSubviews on every scroll/zoom frame as
        // bounds.origin moves; only rebuild the base geometry when the
        // viewport size or image changed.
        if bounds.size != lastViewportSize || needsBaseLayout {
            lastViewportSize = bounds.size
            needsBaseLayout = false
            applyBaseLayout()
        }
        centerImageView()
    }

    private func applyBaseLayout() {
        let fitted = Self.fittedSize(aspect: currentAspect, in: bounds.size)
        minimumZoomScale = 1
        // Reset zoom before updating the image view's frame, because
        // UIScrollView zooms by applying a transform to viewForZooming.
        zoomScale = 1
        imageView.transform = .identity
        imageView.frame = CGRect(origin: .zero, size: fitted)
        contentSize = fitted
        contentOffset = .zero
        if let image = displayedImage {
            let scale = max(traitCollection.displayScale, 1)
            maximumZoomScale = Self.maximumZoomScale(
                imagePixels: CGSize(width: image.width, height: image.height),
                fittedSize: fitted,
                viewportSize: bounds.size,
                displayScale: scale
            )
        } else {
            maximumZoomScale = 1
        }
        centerImageView()
    }

    func centerImageView() {
        imageView.center = Self.centeredPoint(contentSize: contentSize, viewportSize: bounds.size)
    }

    // MARK: - UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        displayedImage != nil ? imageView : nil
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImageView()
    }

    // MARK: - Taps

    @objc private func handleSingleTap() {
        handleSingleTapAction()
    }

    func handleSingleTapAction() {
        guard !isZoomed else { return }
        onClose?()
    }

    @objc private func handleDoubleTap(_ tap: UITapGestureRecognizer) {
        toggleDoubleTapZoom(at: tap.location(in: imageView), animated: true)
    }

    func toggleDoubleTapZoom(at pointInImageView: CGPoint, animated: Bool) {
        guard displayedImage != nil, maximumZoomScale > minimumZoomScale else { return }
        if isZoomed {
            setZoomScale(minimumZoomScale, animated: animated)
        } else {
            let targetScale = Self.doubleTapZoomScale(
                fittedSize: imageView.bounds.size,
                viewportSize: bounds.size,
                maximumZoomScale: maximumZoomScale
            )
            let clamped = CGPoint(
                x: min(max(pointInImageView.x, 0), imageView.bounds.width),
                y: min(max(pointInImageView.y, 0), imageView.bounds.height)
            )
            let rect = Self.zoomRect(forScale: targetScale, centeredAt: clamped, viewportSize: bounds.size)
            zoom(to: rect, animated: animated)
        }
    }

    // MARK: - Geometry

    /// The largest size with `aspect` (width / height) that fits inside `viewport`.
    static func fittedSize(aspect: CGFloat, in viewport: CGSize) -> CGSize {
        guard viewport.width > 0, viewport.height > 0, aspect > 0 else { return .zero }
        let viewportAspect = viewport.width / viewport.height
        if aspect > viewportAspect {
            return CGSize(width: viewport.width, height: viewport.width / aspect)
        } else {
            return CGSize(width: viewport.height * aspect, height: viewport.height)
        }
    }

    /// Maximum zoom scale: at least 4x, or enough to inspect high-resolution
    /// or extreme-aspect images comfortably, capped at 12x.
    static func maximumZoomScale(imagePixels: CGSize, fittedSize: CGSize, viewportSize: CGSize, displayScale: CGFloat) -> CGFloat {
        guard fittedSize.width > 0, fittedSize.height > 0 else { return 4 }
        let nativeScale = displayScale > 0 ? imagePixels.width / (fittedSize.width * displayScale) : 1
        let fillScale = max(viewportSize.width / fittedSize.width, viewportSize.height / fittedSize.height)
        return min(max(4, nativeScale * 2, fillScale * 2), 12)
    }

    /// Double-tap zoom scale: fills the shorter dimension when reasonable,
    /// staying between 2.5x and 4x (clamped by `maximumZoomScale`).
    static func doubleTapZoomScale(fittedSize: CGSize, viewportSize: CGSize, maximumZoomScale: CGFloat) -> CGFloat {
        guard fittedSize.width > 0, fittedSize.height > 0 else { return min(2.5, maximumZoomScale) }
        let fillScale = max(viewportSize.width / fittedSize.width, viewportSize.height / fittedSize.height)
        return min(maximumZoomScale, max(2.5, min(fillScale, 4)))
    }

    /// The target rect in unscaled `imageView` coordinates for `UIScrollView.zoom(to:animated:)`.
    static func zoomRect(forScale scale: CGFloat, centeredAt point: CGPoint, viewportSize: CGSize) -> CGRect {
        guard scale > 0 else { return .zero }
        let width = viewportSize.width / scale
        let height = viewportSize.height / scale
        return CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height)
    }

    /// Centers the zoomed content view within the viewport whenever a dimension
    /// is smaller than the viewport, and anchors it at 0 once larger.
    static func centeredPoint(contentSize: CGSize, viewportSize: CGSize) -> CGPoint {
        let offsetX = max((viewportSize.width - contentSize.width) / 2, 0)
        let offsetY = max((viewportSize.height - contentSize.height) / 2, 0)
        return CGPoint(x: contentSize.width / 2 + offsetX, y: contentSize.height / 2 + offsetY)
    }
}
