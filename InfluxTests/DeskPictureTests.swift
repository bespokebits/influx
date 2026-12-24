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
/// article open beside its row or over the timeline. Each picture is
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
        Shape(name: "mac-medium", width: 1010, height: 800),
        Shape(name: "mac-narrow", width: 520, height: 800),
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

            #if os(macOS)
            let feed = try #require(host.timeline)
            let before = feed.contentView.bounds
            let layout = try #require((feed.documentView as? NSCollectionView)?.collectionViewLayout as? PrecomputedLayout)
            let version = layout.model?.version
            try await Task.sleep(for: .milliseconds(500))
            #expect(feed === host.timeline, "idle feed changed")
            #endif

            // An article near the reader's place, opened as from its row.
            guard desk.showsPane else { continue }
            let rows = try await app.store.rows()
            let isArticle = { (row: TimelineRow) in row.kind == .article && row.url.flatMap(URL.init(string:)) != nil }
            let article = try #require(rows.suffix(60).first(where: isArticle) ?? rows.last(where: isArticle))
            let url = try #require(article.url.flatMap(URL.init(string:)))
            desk.show(.article(ArticleDestination(row: article, url: url)), rowKey: article.mergeKey)
            try await Task.sleep(for: .seconds(2))
            try record(host.picture(), "\(shape.name)-open-\(look)")

            #if os(macOS)
            #expect(feed === host.timeline)
            #expect(feed.contentView.bounds == before)
            #expect(layout.model?.version == version)
            #endif
            desk.close()
            try await Task.sleep(for: .milliseconds(500))
            #if os(macOS)
            #expect(host.width == shape.width)
            #expect(feed.contentView.bounds == before)
            #expect(layout.model?.version == version)
            #endif
        }
    }

    private func waitForRows(_ store: InfluxStore) async throws {
        for _ in 0..<100 {
            if try await store.rows().count >= 300 { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("the sample timeline didn't load")
    }

}

/// Attaches a picture to the test and writes it to the temporary folder,
/// printing its path.
@MainActor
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

/// The flat pages (Settings, the views' editors) and the sign-in bar, drawn
/// in-process like the Desk, in light and dark: on an iPhone's screen, or in
/// a Mac sheet's size.
@MainActor
@Suite(.serialized) struct PagePictures {
    #if os(iOS)
    private static let device = "phone"
    private static let size = CGSize(width: 393, height: 1500)
    #else
    private static let device = "mac"
    private static let size = CGSize(width: 520, height: 1300)
    #endif

    @Test func draw() async throws {
        #if os(iOS)
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        #endif
        let app = AppModel.sample(count: 40)
        app.views.start()
        app.feeds.start()
        await app.accounts.load()
        try await until { app.feeds.sources.count > 5 }
        // The sources arrive before the accounts made from them.
        await app.accounts.load()
        let service = SyncService(server: SyncServiceStub.server, store: app.store, credentials: InMemoryCredentialStore(),
                                  placeKeys: SyncServiceStub.placeKeys(), http: StubSyncServer(subscription: .required),
                                  apple: StubAppleSignIn(), transport: nil, selling: SyncServiceStub.selling)
        service.start()
        let view = try #require(await app.views.add(name: "Morning", sourceIDs: [app.feeds.sources[0].id, app.feeds.sources[4].id]))
        await app.views.save(ContentFilter(pattern: "spoilers", match: .keyword, viewID: view.id))
        await app.views.save(ContentFilter(pattern: "^Ad:", match: .regex, viewID: view.id))
        try await until { app.views.saved.count == 1 && app.views.filters(for: view.id).count == 2 }

        try await draw("settings", SettingsScreen(feeds: app.feeds, accounts: app.accounts, requests: SourcesRequests(),
                                                  syncService: service, views: app.views))
        try await draw("settings-without-a-server", SettingsScreen(feeds: app.feeds, accounts: app.accounts, requests: SourcesRequests(),
                                                                   views: app.views))
        await service.signIn()
        try await draw("settings-signed-in", SettingsScreen(feeds: app.feeds, accounts: app.accounts, requests: SourcesRequests(),
                                                            syncService: service, views: app.views))
        await service.subscribe()
        try await draw("settings-subscribed", SettingsScreen(feeds: app.feeds, accounts: app.accounts, requests: SourcesRequests(),
                                                             syncService: service, views: app.views))
        try await draw("view-editor", ViewEditorSheet(views: app.views, feeds: app.feeds, viewID: view.id))
        try await draw("view-editor-all", ViewEditorSheet(views: app.views, feeds: app.feeds, viewID: SavedView.allID))
        try await draw("new-view", NewViewSheet(views: app.views, feeds: app.feeds))
        try await draw("add-filter", AddFilterSheet(views: app.views, viewID: view.id))
        #expect(app.accounts.accounts.count > 1)
        try await draw("sign-in-list", SignInList(accounts: app.accounts, states: app.feeds.states))
        try await draw("sign-in-bar", VStack(spacing: 0) {
            SignInAlert(accounts: app.accounts, states: app.feeds.states)
            Spacer()
        }
        .background(Color.paint(Broadsheet.paper)))
    }

    private func draw(_ name: String, _ view: some View) async throws {
        for dark in [false, true] {
            let host = Host(view, size: Self.size, dark: dark)
            defer { host.close() }
            try await Task.sleep(for: .milliseconds(800))
            try record(host.picture(), "\(Self.device)-\(name)-\(dark ? "dark" : "light")")
        }
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("the sample library didn't load")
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
    /// Draws as the window in use: any other draws every switch grey.
    private final class ActiveWindow: NSWindow {
        @objc func hasKeyAppearance() -> Bool { true }
    }

    private let window: NSWindow
    var width: CGFloat { window.frame.width }
    var timeline: TimelineScrollView? {
        guard let content = window.contentView else { return nil }
        var views = [content]
        while let view = views.popLast() {
            if let feed = view as? TimelineScrollView { return feed }
            views.append(contentsOf: view.subviews)
        }
        return nil
    }

    init(_ view: some View, size: CGSize, dark: Bool) {
        window = ActiveWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .resizable, .fullSizeContentView],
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
