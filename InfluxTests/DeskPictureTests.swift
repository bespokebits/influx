import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import Testing
import InfluxKit
@testable import Influx
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The Desk (ADR 0059) drawn in-process at the widths it is designed for,
/// over the sample timeline, in light and dark: nothing open, then an
/// article open beside its row and, where the pane folds, the article
/// folded away to its tab. Each picture is
/// attached to the test and written to the test's temporary folder, whose
/// path the test prints. Macs draw with `cacheDisplay`, never a capture of
/// the screen.
@MainActor
@Suite(.serialized) struct DeskPictures {
    struct Shape: Sendable, CustomTestStringConvertible {
        let name: String
        let width: CGFloat
        let height: CGFloat
        var testDescription: String { name }
    }

    #if os(iOS)
    // Widths an iPad screen has, and Slide Over's iPhone layout. A view
    // hosted narrower than its window doesn't show how the split view lays
    // out in a narrow window, so DeskTests (UI) takes portrait instead.
    nonisolated static let shapes = [
        Shape(name: "ipad-13-landscape", width: 1376, height: 1032),
        Shape(name: "ipad-11-landscape", width: 1210, height: 834),
        Shape(name: "ipad-slide-over", width: 375, height: 900),
    ]
    #else
    nonisolated static let shapes = [
        Shape(name: "mac-wide", width: 1440, height: 900),
        Shape(name: "mac-medium", width: 1100, height: 800),
        Shape(name: "mac-narrow", width: 720, height: 800),
    ]
    #endif

    @Test(arguments: shapes)
    func draw(_ shape: Shape) async throws {
        #if os(iOS)
        // iPad widths mean nothing on an iPhone's simulator, the default
        // for the unit tests.
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        #endif
        for dark in [false, true] {
            let app = AppModel.sample(count: 400, ahead: 60)
            let desk = Desk(app: app)
            let host = Host(RootView(app: app, desk: desk), size: CGSize(width: shape.width, height: shape.height), dark: dark)
            defer { host.close() }
            try await waitForRows(app.store)
            try await Task.sleep(for: .seconds(2))
            let look = dark ? "dark" : "light"
            try record(host.picture(), "\(shape.name)-\(look)")

            // An article near the reader's place, opened as from its row.
            guard desk.showsPane else { continue }
            let rows = try await app.store.rows()
            let isArticle = { (row: TimelineRow) in row.kind == .article && row.url.flatMap(URL.init(string:)) != nil }
            let article = try #require(rows.suffix(60).first(where: isArticle) ?? rows.last(where: isArticle))
            let url = try #require(article.url.flatMap(URL.init(string:)))
            desk.show(.article(ArticleDestination(row: article, url: url)), rowKey: article.mergeKey)
            try await Task.sleep(for: .seconds(2))
            try record(host.picture(), "\(shape.name)-open-\(look)")

            // Folded, the article slid back to its tab.
            guard desk.arrangement == .folded else { continue }
            desk.slidOver = false
            try await Task.sleep(for: .seconds(1))
            try record(host.picture(), "\(shape.name)-tab-\(look)")
        }
    }

    private func waitForRows(_ store: InfluxStore) async throws {
        for _ in 0..<100 {
            if try await store.rows().count >= 300 { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("the sample timeline didn't load")
    }

    private func record(_ image: CGImage?, _ name: String) throws {
        let image = try #require(image, "no picture of \(name)")
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        Attachment.record(data as Data, named: "\(name).png")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("desk-pictures", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(name).png")
        try (data as Data).write(to: file)
        print("desk picture: \(file.path)")
    }
}

/// A window of one size holding the view.
@MainActor
private final class Host {
    #if os(iOS)
    private let window: UIWindow
    private let controller: UIViewController

    init(_ view: some View, size: CGSize, dark: Bool) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        controller = UIHostingController(rootView: view)
        root.addChild(controller)
        controller.view.frame = CGRect(origin: .zero, size: size)
        controller.view.autoresizingMask = []
        root.view.addSubview(controller.view)
        controller.didMove(toParent: root)
    }

    func picture() -> CGImage? {
        let view = controller.view!
        let renderer = UIGraphicsImageRenderer(bounds: view.bounds)
        return renderer.image { _ in view.drawHierarchy(in: view.bounds, afterScreenUpdates: true) }.cgImage
    }

    func close() {
        controller.view.removeFromSuperview()
        window.isHidden = true
    }
    #else
    private let window: NSWindow

    init(_ view: some View, size: CGSize, dark: Bool) {
        window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentViewController = NSHostingController(rootView: view)
        window.setContentSize(size)
        window.orderFront(nil)
    }

    func picture() -> CGImage? {
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.cgImage
    }

    func close() { window.close() }
    #endif
}
