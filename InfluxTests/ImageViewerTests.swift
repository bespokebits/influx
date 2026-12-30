import CoreGraphics
import Foundation
import SwiftUI
import Testing
import InfluxKit
@testable import Influx
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Moving through a post's pictures in the image viewer: a swipe on iPhone
/// and iPad (`PictureTests` swipes for real), buttons and arrow keys on the
/// Mac.
@MainActor
@Suite(.serialized) struct ImageViewerTests {
    private func pictures(_ count: Int, openedAt index: Int = 0) throws -> PostPictures {
        let media = (0..<count).compactMap {
            Item.Media(kind: .image, url: "seed:image/viewer-\($0)", width: $0 == 1 ? 900 : 1200, height: $0 == 1 ? 1200 : 900)
        }
        return try #require(PostPictures(in: media, openedAt: index))
    }

    @Test func viewerRequestsOriginalEvenAtTheRowsDecodeLimit() throws {
        let reference = try #require(SammyMediaReference("sammy-media:reader/feed/photo"))
        let media = try #require(Item.Media(kind: .image, url: reference.string, width: 8000, height: 6000))
        let viewer = ImageViewer.request(for: media)
        let row = MediaRequest(url: media.url, pixels: viewer.pixels)
        #expect(viewer.pixels < media.width)
        #expect(viewer.sourcePixels == nil)
        #expect(row.sourcePixels == viewer.pixels)
        #expect(row.key != viewer.key)
    }

    @Test func controlsHaveTheirOwnSpaceWithoutNarrowingThePicture() {
        for size in [CGSize(width: 1440, height: 900), CGSize(width: 1024, height: 768),
                     CGSize(width: 320, height: 600), CGSize(width: 390, height: 760)] {
            let layout = PictureLayout(in: size)
            #expect(!layout.controls.intersects(layout.viewport))
            #expect(layout.viewport.width == size.width)
            #expect(layout.viewport.height == size.height - 52)
            #expect(layout.viewport.maxY == size.height)
        }
        let short = CGSize(width: 480, height: 360)
        #expect(PictureLayout(in: short).viewport.size == short)
    }

    #if os(iOS)
    @Test func opensOnThePickedPictureWithItsNeighboursEitherSide() throws {
        let pages = PicturePages(try pictures(4, openedAt: 2), onTap: {}, onTurn: { _ in })
        let current = try #require(pages.current)
        #expect(current.index == 2)
        let source = try #require(pages.dataSource)
        let before = try #require(source.pageViewController(pages, viewControllerBefore: current) as? PicturePage)
        let after = try #require(source.pageViewController(pages, viewControllerAfter: current) as? PicturePage)
        #expect(before.index == 1 && after.index == 3)
        #expect(source.pageViewController(pages, viewControllerAfter: after) == nil, "there is one past the last")
        let first = try #require(source.pageViewController(pages, viewControllerBefore: before) as? PicturePage)
        #expect(first.index == 0)
        #expect(source.pageViewController(pages, viewControllerBefore: first) == nil, "there is one before the first")
        // Ready before they are swiped to.
        #expect(before.picture.imageView.image != nil && after.picture.imageView.image != nil)
    }

    /// With no data source the pages don't move, not even to spring back.
    @Test func onePictureHasNothingToSwipeTo() throws {
        let pages = PicturePages(try pictures(1), onTap: {}, onTurn: { _ in })
        #expect(pages.current?.index == 0)
        #expect(pages.dataSource == nil)
    }

    @Test func turningThePageSaysWhichPictureShowsAndZoomsTheLastOneOut() throws {
        var turns: [Int] = []
        let pages = PicturePages(try pictures(3), onTap: {}) { turns.append($0) }
        let first = try #require(pages.current)
        first.picture.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        first.picture.layoutIfNeeded()
        first.picture.setZoomScale(3, animated: false)
        #expect(first.picture.isZoomed)
        let second = try #require(pages.dataSource?.pageViewController(pages, viewControllerAfter: first))

        // A swipe let go too soon springs back, and changes nothing.
        pages.delegate?.pageViewController?(pages, didFinishAnimating: true, previousViewControllers: [first], transitionCompleted: false)
        #expect(turns.isEmpty && first.picture.isZoomed)

        pages.setViewControllers([second], direction: .forward, animated: false)
        pages.delegate?.pageViewController?(pages, didFinishAnimating: true, previousViewControllers: [first], transitionCompleted: true)
        #expect(turns == [1])
        #expect(!first.picture.isZoomed)
    }

    @Test func tappingThePictureTogglesControlsWithoutChangingPage() throws {
        var visible = true
        let pages = PicturePages(try pictures(2, openedAt: 1), onTap: { visible.toggle() }, onTurn: { _ in })
        let page = try #require(pages.current)
        page.picture.handleSingleTapAction()
        #expect(!visible)
        page.picture.handleSingleTapAction()
        #expect(visible && pages.current === page)
    }
    #else
    @Test func sheetFollowsTheWindowEvenForSmallPictures() throws {
        let small = try #require(Item.Media(kind: .image, url: "seed:image/small", width: 100, height: 80))
        let post = try #require(PostPictures(in: [small], openedAt: 0))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 380),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let sheet = PictureSheet(post, in: window)
        #expect(sheet.view.frame.size == CGSize(width: 480, height: 360))
        window.setContentSize(CGSize(width: 1600, height: 1000))
        #expect(sheet.preferredContentSize == CGSize(width: 1472, height: 920))
        window.setContentSize(CGSize(width: 450, height: 340))
        #expect(sheet.preferredContentSize == CGSize(width: 450, height: 340))
    }

    @Test func arrowKeysAndEscapeWorkAfterTheButtonsFade() async throws {
        let shown = try pictures(2)
        var closed = 0
        let viewer = Viewer(shown, size: CGSize(width: 480, height: 360)) { closed += 1 }
        defer { viewer.close() }
        let colours = try shown.all.map { try #require(MediaImages.shared.image(for: ImageViewer.request(for: $0))).centre }
        #expect(try await viewer.shows(colours[0]))
        #expect(viewer.doneIsPainted)
        try await Task.sleep(for: .milliseconds(2500))
        #expect(!viewer.doneIsPainted)
        viewer.press(.next)
        #expect(try await viewer.shows(colours[1]))
        try await Task.sleep(for: .milliseconds(250))
        #expect(!viewer.doneIsPainted)
        viewer.press(.previous)
        #expect(try await viewer.shows(colours[0]))
        #expect(!viewer.doneIsPainted)
        viewer.press(.escape)
        try await Task.sleep(for: .milliseconds(200))
        #expect(closed == 1)
    }

    @Test func tabReachesRetryBeforeDoneOnAFailedPicture() async throws {
        let item = try #require(Item.Media(kind: .image, url: "sammy-media:missing/feed/photo", width: 400, height: 300))
        let shown = try #require(PostPictures(in: [item], openedAt: 0))
        var closed = 0
        let viewer = Viewer(shown) { closed += 1 }
        defer { viewer.close() }
        try await Task.sleep(for: .seconds(1))
        viewer.press(.tab)
        try await Task.sleep(for: .milliseconds(200))
        viewer.press(.space)
        try await Task.sleep(for: .milliseconds(500))
        #expect(closed == 0)
        // After retry fails, focus starts on the picture again.
        for _ in 0..<2 {
            viewer.press(.tab)
            try await Task.sleep(for: .milliseconds(200))
        }
        viewer.press(.space)
        try await Task.sleep(for: .milliseconds(200))
        #expect(closed == 1)
    }

    @Test func tabRevealsControlsAndSpaceActivatesTheFocusedButton() async throws {
        let shown = try pictures(2)
        var closed = 0
        let viewer = Viewer(shown, size: CGSize(width: 480, height: 360)) { closed += 1 }
        defer { viewer.close() }
        let colours = try shown.all.map { try #require(MediaImages.shared.image(for: ImageViewer.request(for: $0))).centre }
        #expect(try await viewer.shows(colours[0]))
        try await Task.sleep(for: .milliseconds(2500))
        #expect(!viewer.doneIsPainted)
        viewer.press(.tab)
        try await Task.sleep(for: .milliseconds(400))
        #expect(viewer.doneIsPainted)
        viewer.press(.space)
        #expect(try await viewer.shows(colours[1]))
        #expect(closed == 0)
        // Next is gone. Previous has focus, followed by Done.
        viewer.press(.tab)
        try await Task.sleep(for: .milliseconds(200))
        viewer.press(.space)
        try await Task.sleep(for: .milliseconds(200))
        #expect(closed == 1)
    }

    @Test func theButtonsAndArrowKeysMoveThroughThePictures() async throws {
        let shown = try pictures(3)
        var closed = 0
        let viewer = Viewer(shown) { closed += 1 }
        defer { viewer.close() }
        let colours = try shown.all.map { try #require(MediaImages.shared.image(for: ImageViewer.request(for: $0))).centre }
        #expect(Set(colours).count == 3, "the sample pictures look alike")

        #expect(try await viewer.shows(colours[0]))
        try await viewer.click(.next)
        #expect(try await viewer.shows(colours[1]))
        try await viewer.click(.next)
        #expect(try await viewer.shows(colours[2]))
        // One more click at the last picture stays there, and doesn't reach
        // the picture under the button.
        try await viewer.click(.next)
        #expect(try await viewer.shows(colours[2]))
        try await viewer.click(.previous)
        #expect(try await viewer.shows(colours[1]))
        viewer.press(.previous)
        #expect(try await viewer.shows(colours[0]))
        viewer.press(.previous)
        #expect(try await viewer.shows(colours[0]))
        viewer.press(.next)
        #expect(try await viewer.shows(colours[1]))
        #expect(closed == 0)
        try await viewer.click(.picture)
        try await Task.sleep(for: .milliseconds(600))
        #expect(closed == 1)
    }

    @Test func opensOnThePickedPicture() async throws {
        let shown = try pictures(3, openedAt: 2)
        let viewer = Viewer(shown) {}
        defer { viewer.close() }
        let picked = try #require(MediaImages.shared.image(for: ImageViewer.request(for: shown.all[2]))).centre
        #expect(try await viewer.shows(picked))
    }

    /// The viewer in a window, clicked and typed at in-process.
    @MainActor
    private final class Viewer {
        enum Spot { case previous, next, picture }

        /// SwiftUI ignores a tap while the app isn't the active one, unless
        /// the view takes the first click. macOS decides which app is active,
        /// and can refuse a test that asks.
        private final class FirstClickView: NSHostingView<ImageViewer> {
            override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        }

        private let window: NSWindow
        private let size: CGSize

        init(_ pictures: PostPictures, size: CGSize = CGSize(width: 1000, height: 700), close: @escaping () -> Void) {
            self.size = size
            window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.colorSpace = .sRGB
            window.contentView = FirstClickView(rootView: ImageViewer(pictures, close: close))
            window.setContentSize(size)
            window.makeKeyAndOrderFront(nil)
        }

        func close() { window.close() }

        /// Through the window, whose gesture recognizers see a click there and
        /// not one handed to the view. A tap needs a moment between its press
        /// and its release.
        func click(_ spot: Spot) async throws {
            let offset: CGFloat = switch spot { case .previous: -60; case .next: 60; case .picture: 0 }
            let point = NSPoint(x: size.width / 2 + offset, y: spot == .picture ? size.height / 2 : size.height - 26)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    window.sendEvent(event)
                }
                try await Task.sleep(for: .milliseconds(80))
            }
        }

        // Sample the white right margin of Done, outside the square seed image.
        var doneIsPainted: Bool {
            guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
            view.cacheDisplay(in: view.bounds, to: rep)
            let x = Int((size.width - 22) * CGFloat(rep.pixelsWide) / size.width)
            let y = Int(26 * CGFloat(rep.pixelsHigh) / size.height)
            return (rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 0) > 0.9
        }

        enum Key { case previous, next, escape, tab, space }

        func press(_ keyPressed: Key) {
            let (key, code): (Int, UInt16) = switch keyPressed {
            case .previous: (NSLeftArrowFunctionKey, 123)
            case .next: (NSRightArrowFunctionKey, 124)
            case .escape: (27, 53)
            case .tab: (9, 48)
            case .space: (32, 49)
            }
            let characters = String(UnicodeScalar(key)!)
            let flags: NSEvent.ModifierFlags = keyPressed == .previous || keyPressed == .next ? [.numericPad, .function] : []
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) {
                // As the app does: shortcuts first.
                if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
            }
        }

        /// Whether the picture with this colour in its middle comes up.
        func shows(_ colour: CGImage.Pixel) async throws -> Bool {
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(100))
                guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: rep)
                if let centre = rep.cgImage?.centre, centre.isClose(to: colour) { return true }
            }
            return false
        }
    }
    #endif
}

#if os(macOS)
private extension CGImage {
    struct Pixel: Hashable {
        var red, green, blue: Int

        func isClose(to other: Pixel) -> Bool {
            [red - other.red, green - other.green, blue - other.blue].allSatisfy { abs($0) <= 6 }
        }
    }

    /// The colour in the middle, in sRGB.
    var centre: Pixel {
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(self, in: CGRect(x: -CGFloat(width) / 2, y: -CGFloat(height) / 2, width: CGFloat(width), height: CGFloat(height)))
        return Pixel(red: Int(bytes[0]), green: Int(bytes[1]), blue: Int(bytes[2]))
    }
}
#endif
