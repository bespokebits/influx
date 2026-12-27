// Both the timeline and an open post present the same sheet, sized from
// the window containing the click (which can have several narrow panes).
import AppKit
import SwiftUI
import InfluxKit

final class PictureSheet: NSViewController {
    private let pictures: PostPictures
    private weak var parentWindow: NSWindow?

    static func size(in available: CGSize) -> CGSize {
        // Leave a little of the app in view. In a small window use the
        // space right up to its edges before going below the minimum.
        func fit(_ length: CGFloat, minimum: CGFloat) -> CGFloat {
            min(length, max(minimum, (length * 0.92).rounded(.down)))
        }
        return CGSize(width: fit(available.width, minimum: 480), height: fit(available.height, minimum: 360))
    }

    init(_ pictures: PostPictures, in window: NSWindow) {
        self.pictures = pictures
        parentWindow = window
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = Self.size(in: window.contentLayoutRect.size)
        NotificationCenter.default.addObserver(self, selector: #selector(resize), name: NSWindow.didResizeNotification, object: window)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let host = NSHostingView(rootView: ImageViewer(pictures) { [weak self] in
            guard let self else { return }
            presentingViewController?.dismiss(self)
        })
        host.sizingOptions = []
        host.setFrameSize(preferredContentSize)
        view = host
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        resize()
    }

    @objc private func resize() {
        guard let parentWindow else { return }
        let size = Self.size(in: parentWindow.contentLayoutRect.size)
        preferredContentSize = size
        view.window?.setContentSize(size)
    }
}

/// A presentation point in the Reader's own hosting view.
struct PicturePresenter: NSViewControllerRepresentable {
    let controller: NSViewController

    func makeNSViewController(context: Context) -> NSViewController {
        controller.view = NSView()
        return controller
    }

    func updateNSViewController(_ controller: NSViewController, context: Context) {}
}
