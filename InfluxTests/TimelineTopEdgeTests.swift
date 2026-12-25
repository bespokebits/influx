#if os(macOS)
import AppKit
import Testing
@testable import Influx

// Posts scrolling under the Mac's toolbar fade into it, or meet a hairline
// when the reader asked for less transparency or more contrast.
@MainActor
@Suite(.serialized) struct TimelineTopEdgeTests {
    @Test func itLiesAcrossTheTopOfTheTimelineAndTakesNoClicks() throws {
        let controller = TimelineViewController(app: .sample(count: 40), viewID: "all",
                                                jumps: TimelineJumps(), items: TimelineItems())
        defer { controller.tearDown() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        for width in [520.0, 900.0] {
            window.setContentSize(NSSize(width: width, height: 800))
            controller.view.layoutSubtreeIfNeeded()
            let edge = controller.topEdge
            #expect(edge.frame.width == controller.view.bounds.width)
            #expect(edge.frame.maxY == controller.view.bounds.maxY)
            #expect(edge.frame.height == TimelineTopEdge.height)
        }
        let middle = NSPoint(x: controller.topEdge.frame.midX, y: controller.topEdge.frame.midY)
        let hit = try #require(controller.view.hitTest(controller.view.convert(middle, to: controller.view.superview)))
        #expect(hit.isDescendant(of: controller.scrollView))
    }

    /// What it covers stays readable, and the first post at rest is clear of it.
    @Test func itIsShorterThanALineAndTheSpaceAboveARow() {
        #expect(TimelineTopEdge.height < Broadsheet.lineHeight(Typography().body))
        #expect(TimelineTopEdge.height <= RowLayout.top)
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func theFadeGoesFromPaperToNothing(_ name: NSAppearance.Name) throws {
        let (pixels, paper) = try draw(.fade, name)
        let top = try #require(pixels.first)
        #expect(top.alphaComponent > 0.97)
        #expect(abs(top.redComponent - paper.redComponent) < 0.05)
        #expect(try #require(pixels.last).alphaComponent < 0.03)
        for (above, below) in zip(pixels, pixels.dropFirst()) {
            #expect(below.alphaComponent <= above.alphaComponent)
        }
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func theLineIsOnePointUnderTheBar(_ name: NSAppearance.Name) throws {
        let (pixels, _) = try draw(.line, name)
        #expect(try #require(pixels.first).alphaComponent > 0.99)
        #expect(pixels.dropFirst().allSatisfy { $0.alphaComponent == 0 })
    }

    /// The edge drawn at one pixel per point, read down its middle from the
    /// top, and the paper it should match.
    private func draw(_ style: TimelineTopEdge.Style, _ name: NSAppearance.Name) throws -> ([NSColor], NSColor) {
        let edge = TimelineTopEdge(frame: NSRect(x: 0, y: 0, width: 20, height: TimelineTopEdge.height))
        edge.appearance = NSAppearance(named: name)
        edge.forcedStyle = style
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 20, pixelsHigh: Int(TimelineTopEdge.height), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        // Drawn over what is there, so start from nothing.
        memset(try #require(rep.bitmapData), 0, rep.bytesPerRow * rep.pixelsHigh)
        edge.cacheDisplay(in: edge.bounds, to: rep)
        var paper: NSColor?
        edge.effectiveAppearance.performAsCurrentDrawingAppearance {
            paper = Broadsheet.paper.usingColorSpace(.deviceRGB)
        }
        return (try (0..<rep.pixelsHigh).map { try #require(rep.colorAt(x: 10, y: $0)) }, try #require(paper))
    }
}
#endif
