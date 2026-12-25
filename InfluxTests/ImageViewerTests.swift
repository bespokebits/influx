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

    #if os(iOS)
    @Test func opensOnThePickedPictureWithItsNeighboursEitherSide() throws {
        let pages = PicturePages(try pictures(4, openedAt: 2), close: {}, onTurn: { _ in })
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
        let pages = PicturePages(try pictures(1), close: {}, onTurn: { _ in })
        #expect(pages.current?.index == 0)
        #expect(pages.dataSource == nil)
    }

    @Test func turningThePageSaysWhichPictureShowsAndZoomsTheLastOneOut() throws {
        var turns: [Int] = []
        let pages = PicturePages(try pictures(3), close: {}) { turns.append($0) }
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

    @Test func aTapOnAPictureCloses() throws {
        var closed = 0
        let pages = PicturePages(try pictures(2, openedAt: 1), close: { closed += 1 }, onTurn: { _ in })
        try #require(pages.current).picture.handleSingleTapAction()
        #expect(closed == 1)
    }
    #else
    /// The window's size holds every picture, so the buttons stay put.
    @Test func theWindowHoldsEachPicture() throws {
        let one = ImageViewer.idealSize(try pictures(1).all)
        #expect(one == CGSize(width: 1066.6666666666667, height: 800) || abs(one.width / one.height - 4.0 / 3) < 0.001)
        let two = ImageViewer.idealSize(try pictures(2).all)
        #expect(two.width == one.width && two.height == 800)
        let small = try #require(Item.Media(kind: .image, url: "seed:image/small", width: 100, height: 80))
        #expect(ImageViewer.idealSize([small]) == CGSize(width: 480, height: 360))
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
        private let size = CGSize(width: 1000, height: 700)

        init(_ pictures: PostPictures, close: @escaping () -> Void) {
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
            let x = switch spot { case .previous: 34.0; case .next: size.width - 34; case .picture: size.width / 2 }
            // The button works down its whole side, not only on its arrow.
            let point = NSPoint(x: x, y: spot == .picture ? 350 : 300)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    window.sendEvent(event)
                }
                try await Task.sleep(for: .milliseconds(80))
            }
        }

        func press(_ spot: Spot) {
            let (key, code) = spot == .next ? (NSRightArrowFunctionKey, UInt16(124)) : (NSLeftArrowFunctionKey, UInt16(123))
            let characters = String(UnicodeScalar(key)!)
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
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
