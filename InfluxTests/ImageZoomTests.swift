#if os(iOS)
import CoreGraphics
import SwiftUI
import Testing
import UIKit
import InfluxKit
@testable import Influx

@MainActor @Suite struct ImageZoomTests {
    private func sampleCGImage(width: Int, height: Int) throws -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try #require(context.makeImage())
    }

    @Test func fittedSizeMatchesAspectInPortraitViewport() {
        let viewport = CGSize(width: 390, height: 844)
        let landscape = ZoomableImageScrollView.fittedSize(aspect: 2.0, in: viewport)
        #expect(abs(landscape.width - 390) < 0.01)
        #expect(abs(landscape.height - 195) < 0.01)

        let tall = ZoomableImageScrollView.fittedSize(aspect: 0.25, in: viewport)
        #expect(abs(tall.height - 844) < 0.01)
        #expect(abs(tall.width - 211) < 0.01)

        #expect(ZoomableImageScrollView.fittedSize(aspect: 1.5, in: .zero) == .zero)
    }

    @Test func maximumZoomScaleAllowsAtLeast4xAndCapsAt12x() {
        let viewport = CGSize(width: 393, height: 852)
        let normal = ZoomableImageScrollView.maximumZoomScale(
            imagePixels: CGSize(width: 1200, height: 1600),
            fittedSize: CGSize(width: 393, height: 524),
            viewportSize: viewport,
            displayScale: 3
        )
        #expect(normal >= 4)

        let panorama = ZoomableImageScrollView.maximumZoomScale(
            imagePixels: CGSize(width: 6000, height: 600),
            fittedSize: CGSize(width: 393, height: 39.3),
            viewportSize: viewport,
            displayScale: 3
        )
        #expect(panorama == 12)
    }

    @Test func centeredPointCentersWhenSmallerAndAnchorsWhenLarger() {
        let viewport = CGSize(width: 400, height: 800)
        let small = ZoomableImageScrollView.centeredPoint(contentSize: CGSize(width: 400, height: 200), viewportSize: viewport)
        #expect(small == CGPoint(x: 200, y: 400))

        let wide = ZoomableImageScrollView.centeredPoint(contentSize: CGSize(width: 800, height: 400), viewportSize: viewport)
        #expect(wide == CGPoint(x: 400, y: 400))

        let huge = ZoomableImageScrollView.centeredPoint(contentSize: CGSize(width: 1600, height: 1200), viewportSize: viewport)
        #expect(huge == CGPoint(x: 800, y: 600))
    }

    @Test func placeholderDoesNotZoomUntilImageLoads() {
        var closed = 0
        let scroll = ZoomableImageScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        scroll.configure(image: nil, aspect: 16.0 / 9.0, accessibilityLabel: "Photo") { closed += 1 }
        scroll.layoutIfNeeded()

        #expect(scroll.viewForZooming(in: scroll) == nil)
        #expect(scroll.maximumZoomScale == 1)
        #expect(scroll.imageView.accessibilityLabel == "Photo")
        #expect(abs(scroll.imageView.center.x - 200) < 0.5)
        #expect(abs(scroll.imageView.center.y - 400) < 0.5)

        scroll.handleSingleTapAction()
        #expect(closed == 1)
    }

    @Test func loadedImageEnablesPinchZoomAndCentersDuringZoom() throws {
        let image = try sampleCGImage(width: 1600, height: 800)
        let scroll = ZoomableImageScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        scroll.configure(image: image, aspect: 2.0, accessibilityLabel: "Wide photo") {}
        scroll.layoutIfNeeded()

        #expect(scroll.viewForZooming(in: scroll) === scroll.imageView)
        #expect(scroll.pinchGestureRecognizer?.isEnabled == true)
        #expect(scroll.minimumZoomScale == 1)
        #expect(scroll.maximumZoomScale >= 4)
        #expect(!scroll.isZoomed)
        #expect(abs(scroll.imageView.frame.width - 400) < 0.5)
        #expect(abs(scroll.imageView.frame.height - 200) < 0.5)
        #expect(abs(scroll.imageView.center.y - 400) < 0.5)

        scroll.setZoomScale(2.0, animated: false)
        scroll.layoutIfNeeded()
        #expect(scroll.isZoomed)
        #expect(abs(scroll.contentSize.width - 800) < 0.5)
        #expect(abs(scroll.contentSize.height - 400) < 0.5)
        #expect(abs(scroll.imageView.center.x - 400) < 0.5)
        #expect(abs(scroll.imageView.center.y - 400) < 0.5)
    }

    @Test func singleTapClosesOnlyWhenZoomedOut() throws {
        let image = try sampleCGImage(width: 1200, height: 900)
        var closed = 0
        let scroll = ZoomableImageScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        scroll.configure(image: image, aspect: 4.0 / 3.0, accessibilityLabel: "Photo") { closed += 1 }
        scroll.layoutIfNeeded()

        scroll.setZoomScale(2.5, animated: false)
        #expect(scroll.isZoomed)
        scroll.handleSingleTapAction()
        #expect(closed == 0)

        scroll.setZoomScale(1.0, animated: false)
        #expect(!scroll.isZoomed)
        scroll.handleSingleTapAction()
        #expect(closed == 1)
    }

    @Test func doubleTapTogglesZoomInAndOut() throws {
        let image = try sampleCGImage(width: 1600, height: 1200)
        let scroll = ZoomableImageScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        scroll.configure(image: image, aspect: 4.0 / 3.0, accessibilityLabel: "Photo") {}
        scroll.layoutIfNeeded()

        scroll.toggleDoubleTapZoom(at: CGPoint(x: 300, y: 150), animated: false)
        #expect(scroll.isZoomed)
        #expect(scroll.zoomScale > 2.0)

        scroll.toggleDoubleTapZoom(at: CGPoint(x: 300, y: 150), animated: false)
        #expect(!scroll.isZoomed)
        #expect(abs(scroll.zoomScale - 1.0) < 0.01)
    }

    @Test func doubleTapZoomsTowardTappedSide() throws {
        let wide = try sampleCGImage(width: 1600, height: 800)
        let scroll = ZoomableImageScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        scroll.configure(image: wide, aspect: 2.0, accessibilityLabel: "Wide") {}
        scroll.layoutIfNeeded()

        scroll.toggleDoubleTapZoom(at: CGPoint(x: 350, y: 100), animated: false)
        #expect(scroll.isZoomed)
        #expect(scroll.contentOffset.x > 100)

        scroll.toggleDoubleTapZoom(at: CGPoint(x: 350, y: 100), animated: false)
        #expect(!scroll.isZoomed)

        scroll.toggleDoubleTapZoom(at: CGPoint(x: 50, y: 100), animated: false)
        #expect(scroll.isZoomed)
        #expect(scroll.contentOffset.x < 10)

        let tall = try sampleCGImage(width: 800, height: 2000)
        scroll.configure(image: tall, aspect: 0.4, accessibilityLabel: "Tall") {}
        scroll.layoutIfNeeded()

        scroll.toggleDoubleTapZoom(at: CGPoint(x: 160, y: 720), animated: false)
        #expect(scroll.isZoomed)
        #expect(scroll.contentOffset.y > 100)
    }

    @Test func reconfiguringWithSameImageKeepsActiveZoom() throws {
        let image = try sampleCGImage(width: 1000, height: 1000)
        let scroll = ZoomableImageScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        scroll.configure(image: image, aspect: 1.0, accessibilityLabel: "Square") {}
        scroll.layoutIfNeeded()

        scroll.setZoomScale(3.0, animated: false)
        scroll.configure(image: image, aspect: 1.0, accessibilityLabel: "Updated label") {}
        scroll.layoutIfNeeded()

        #expect(abs(scroll.zoomScale - 3.0) < 0.01)
        #expect(scroll.imageView.accessibilityLabel == "Updated label")
    }

    @Test func resizingViewportResetsZoomToFit() throws {
        let image = try sampleCGImage(width: 1600, height: 800)
        let scroll = ZoomableImageScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        scroll.configure(image: image, aspect: 2.0, accessibilityLabel: "Wide") {}
        scroll.layoutIfNeeded()

        scroll.setZoomScale(3.0, animated: false)
        scroll.frame = CGRect(x: 0, y: 0, width: 800, height: 400)
        scroll.layoutIfNeeded()

        #expect(!scroll.isZoomed)
        #expect(abs(scroll.imageView.frame.width - 800) < 0.5)
        #expect(abs(scroll.imageView.frame.height - 400) < 0.5)
    }

    @Test func imageViewerBuildsForImageMedia() throws {
        let media = try #require(Item.Media(kind: .image, url: "seed:image/zoom-test", width: 1200, height: 900, altText: "Sample"))
        _ = ImageViewer(media: media, close: {}).body
    }
}
#endif
