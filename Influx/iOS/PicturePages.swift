// The pictures of one post side by side, a swipe apart, for the image
// viewer on iPhone and iPad.
import SwiftUI
import UIKit
import InfluxKit

struct PicturePager: UIViewControllerRepresentable {
    let pictures: PostPictures
    /// Follows the picture on screen.
    @Binding var index: Int
    let close: () -> Void

    func makeUIViewController(context: Context) -> PicturePages {
        PicturePages(pictures, close: close) { index = $0 }
    }

    func updateUIViewController(_ pages: PicturePages, context: Context) {}
}

/// One zoomable picture to a page. UIKit gives a swipe to the zoomed
/// picture until its edge is reached, and to the pages after that. A post
/// with one picture has nothing to swipe to, and doesn't move.
final class PicturePages: UIPageViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    private let pictures: [Item.Media]
    private let close: () -> Void
    private let onTurn: (Int) -> Void
    /// The page on screen and its neighbours, which load before they are
    /// swiped to. Pages further off are let go, with their pictures.
    private var pages: [Int: PicturePage] = [:]

    init(_ pictures: PostPictures, close: @escaping () -> Void, onTurn: @escaping (Int) -> Void) {
        self.pictures = pictures.all
        self.close = close
        self.onTurn = onTurn
        super.init(transitionStyle: .scroll, navigationOrientation: .horizontal, options: [.interPageSpacing: 20])
        if self.pictures.count > 1 {
            dataSource = self
            delegate = self
        }
        if let page = page(at: pictures.opened) {
            setViewControllers([page], direction: .forward, animated: false)
        }
        keepNeighbours(of: pictures.opened)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The picture on screen; nil only while there is none.
    var current: PicturePage? { viewControllers?.first as? PicturePage }

    private func page(at index: Int) -> PicturePage? {
        guard pictures.indices.contains(index) else { return nil }
        if let page = pages[index] { return page }
        let page = PicturePage(pictures[index], index: index, close: close)
        pages[index] = page
        return page
    }

    private func keepNeighbours(of index: Int) {
        let near = index - 1...index + 1
        pages = pages.filter { near.contains($0.key) }
        for neighbour in [index + 1, index - 1] { _ = page(at: neighbour) }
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
        keepNeighbours(of: current.index)
        onTurn(current.index)
    }
}

/// One picture, loaded at its full size through `MediaImages`.
final class PicturePage: UIViewController {
    let index: Int
    let picture = ZoomableImageScrollView()
    private let media: Item.Media
    private let close: () -> Void
    private var image: CGImage?
    private var loading: Task<Void, Never>?

    init(_ media: Item.Media, index: Int, close: @escaping () -> Void) {
        self.media = media
        self.index = index
        self.close = close
        super.init(nibName: nil, bundle: nil)
        image = MediaImages.shared.image(for: ImageViewer.request(for: media))
        show()
        load()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    isolated deinit {
        loading?.cancel()
    }

    override func loadView() {
        view = picture
    }

    /// A picture that failed to load is tried again when the reader comes
    /// to it.
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        load()
    }

    private func load() {
        guard image == nil, loading == nil else { return }
        let request = ImageViewer.request(for: media)
        loading = Task { [weak self] in
            let loaded = await MediaImages.shared.load(request)
            guard let self, !Task.isCancelled else { return }
            loading = nil
            guard let loaded else { return }
            image = loaded
            show()
        }
    }

    private func show() {
        let aspect = image.map { CGFloat($0.width) / CGFloat(max($0.height, 1)) } ?? CGFloat(media.aspect)
        picture.configure(image: image, aspect: aspect, accessibilityLabel: media.altText ?? "Image", onClose: close)
    }
}
