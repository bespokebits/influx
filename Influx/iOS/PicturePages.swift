// The pictures of one post side by side, a swipe apart, for the image
// viewer on iPhone and iPad.
import SwiftUI
import UIKit
import InfluxKit

struct PicturePager: UIViewControllerRepresentable {
    let pictures: PostPictures
    /// Follows the picture on screen.
    @Binding var index: Int
    let onTap: () -> Void

    func makeUIViewController(context: Context) -> PicturePages {
        PicturePages(pictures, onTap: onTap) { index = $0 }
    }

    func updateUIViewController(_ pages: PicturePages, context: Context) {}
}

/// One zoomable picture to a page. UIKit gives a swipe to the zoomed
/// picture until its edge is reached, and to the pages after that. A post
/// with one picture has nothing to swipe to, and doesn't move.
final class PicturePages: UIPageViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    private let pictures: [Item.Media]
    private let onTap: () -> Void
    private let images: MediaImages
    private let onTurn: (Int) -> Void
    /// The page on screen and its neighbours, which load before they are
    /// swiped to. Pages further off are let go, with their pictures.
    private var pages: [Int: PicturePage] = [:]

    init(_ pictures: PostPictures, images: MediaImages = .shared, onTap: @escaping () -> Void, onTurn: @escaping (Int) -> Void) {
        self.pictures = pictures.all
        self.images = images
        self.onTap = onTap
        self.onTurn = onTurn
        super.init(transitionStyle: .scroll, navigationOrientation: .horizontal, options: [.interPageSpacing: 20])
        if self.pictures.count > 1 {
            dataSource = self
            delegate = self
        }
        if let page = page(at: pictures.opened) {
            setViewControllers([page], direction: .forward, animated: false)
        }
        select(pictures.opened)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The picture on screen; nil only while there is none.
    var current: PicturePage? { viewControllers?.first as? PicturePage }

    private func page(at index: Int) -> PicturePage? {
        guard pictures.indices.contains(index) else { return nil }
        if let page = pages[index] { return page }
        let page = PicturePage(pictures[index], index: index, images: images, onTap: onTap)
        pages[index] = page
        return page
    }

    private func select(_ index: Int) {
        let near = index - 1...index + 1
        pages = pages.filter { near.contains($0.key) }
        for (other, page) in pages where other != index { page.stop() }
        page(at: index)?.load { [weak self] in
            for neighbour in [index + 1, index - 1] { self?.page(at: neighbour)?.load() }
        }
    }

    func pageViewController(_ pages: UIPageViewController, viewControllerBefore page: UIViewController) -> UIViewController? {
        (page as? PicturePage).flatMap { self.page(at: $0.index - 1) }
    }

    func pageViewController(_ pages: UIPageViewController, viewControllerAfter page: UIViewController) -> UIViewController? {
        (page as? PicturePage).flatMap { self.page(at: $0.index + 1) }
    }

    func pageViewController(_ pages: UIPageViewController, didFinishAnimating finished: Bool,
                            previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        guard completed, let current else { return }
        // A picture left zoomed in is whole again when the reader is back.
        for case let left as PicturePage in previousViewControllers where left !== current { left.picture.zoomOut() }
        select(current.index)
        onTurn(current.index)
    }
}

/// One picture, loaded at its full size through `MediaImages`.
final class PicturePage: UIViewController {
    let index: Int
    let picture = ZoomableImageScrollView()
    private let media: Item.Media
    private let onTap: () -> Void
    private let images: MediaImages
    private var image: CGImage?
    private var loading: Task<Void, Never>?
    private let caller = UUID()
    private var onReady: (() -> Void)?
    let status = UIButton(configuration: .plain())

    init(_ media: Item.Media, index: Int, images: MediaImages = .shared, onTap: @escaping () -> Void) {
        self.media = media
        self.index = index
        self.images = images
        self.onTap = onTap
        super.init(nibName: nil, bundle: nil)
        image = images.image(for: ImageViewer.request(for: media))
        show()
        guard image == nil else { return }
        status.isHidden = true
        status.translatesAutoresizingMaskIntoConstraints = false
        picture.addSubview(status)
        NSLayoutConstraint.activate([
            status.centerXAnchor.constraint(equalTo: picture.frameLayoutGuide.centerXAnchor),
            status.centerYAnchor.constraint(equalTo: picture.frameLayoutGuide.centerYAnchor),
            status.widthAnchor.constraint(lessThanOrEqualTo: picture.frameLayoutGuide.widthAnchor)
        ])
        status.addAction(UIAction { [weak self] _ in
            guard let self, let onReady else { return }
            load(onReady: onReady)
        }, for: .touchUpInside)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    isolated deinit {
        loading?.cancel()
    }

    override func loadView() {
        view = picture
    }

    func stop() {
        onReady = nil
        loading?.cancel()
        loading = nil
        status.isHidden = true
    }

    /// A swipe promotes an in-flight neighbour without throwing away its bytes.
    func load(onReady: (() -> Void)? = nil) {
        guard image == nil else { onReady?(); return }
        self.onReady = onReady
        let request = ImageViewer.request(for: media)
        if onReady != nil {
            status.isHidden = false
            status.configuration?.title = nil
            status.configuration?.showsActivityIndicator = true
            status.accessibilityLabel = "Loading image"
            status.isUserInteractionEnabled = false
        }
        guard loading == nil else {
            images.prioritize(request.key, -1, caller: caller)
            return
        }
        loading = Task { [weak self, caller, images] in
            let loaded = await images.loadViewer(request, caller: caller) { self?.onReady != nil }
            guard let self, !Task.isCancelled else { return }
            loading = nil
            if let loaded {
                image = loaded
                status.removeFromSuperview()
                show()
                self.onReady?()
                self.onReady = nil
            } else if self.onReady != nil {
                status.configuration?.showsActivityIndicator = false
                status.configuration?.title = request.failureMessage + " Try again"
                status.configuration?.baseForegroundColor = .label
                status.configuration?.background.backgroundColor = .systemBackground
                status.accessibilityLabel = nil
                status.isUserInteractionEnabled = true
            }
        }
    }

    private func show() {
        let aspect = image.map { CGFloat($0.width) / CGFloat(max($0.height, 1)) } ?? CGFloat(media.aspect)
        picture.configure(image: image, aspect: aspect, accessibilityLabel: media.altText ?? "Image", onTap: onTap)
    }
}
