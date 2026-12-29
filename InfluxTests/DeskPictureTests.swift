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
/// the screen. An ordinary run draws the light look alone and keeps no
/// picture (`Pictures`).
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

    // The mixed pictures need All even if the last visit was to an RSS
    // feed. Restore the test runner's choice before another test can run.
    private func select(_ id: String, in app: AppModel) {
        let key = "InfluxSelectedView"
        let previous = UserDefaults.standard.string(forKey: key)
        app.views.select(id)
        UserDefaults.standard.set(previous, forKey: key)
    }

    @Test(arguments: shapes)
    func draw(_ shape: Shape) async throws {
        #if os(iOS)
        // iPad widths mean nothing on an iPhone's simulator, the default
        // for the unit tests.
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        #endif
        for dark in Pictures.looks {
            let app = AppModel.sample(count: 400, ahead: 60)
            select(SavedView.allID, in: app)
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

    #if os(macOS)
    /// Exercise the collection's own right-click path, entirely in process.
    @Test func postActions() async throws {
        for dark in Pictures.looks {
            let app = AppModel.sample(count: 400, ahead: 60)
            select(SavedView.allID, in: app)
            let menus = FlatMenus()
            let host = Host(RootView(app: app, menus: menus), size: CGSize(width: 920, height: 800), dark: dark)
            defer { host.close() }
            try await waitForRows(app.store)
            try await Task.sleep(for: .seconds(1))
            let scroll = try #require(host.timeline)
            let collection = try #require(scroll.documentView as? NSCollectionView)
            let visible = collection.visibleRect
            let point = collection.convert(CGPoint(x: visible.midX, y: visible.midY), to: nil)
            let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                                                       timestamp: 0, windowNumber: collection.window?.windowNumber ?? 0,
                                                       context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            collection.rightMouseDown(with: event)
            let active = try #require(menus.active)
            #expect(active.items().last?.id == "item-details")
            try await Task.sleep(for: Pictures.settling)
            try record(host.picture(), "mac-post-actions-\(dark ? "dark" : "light")")
            menus.close()
        }
    }

    @Test func sourceAndViewCounts() async throws {
        for dark in Pictures.looks {
            let app = AppModel.sample(count: 400)
            try await waitForRows(app.store)
            let rows = try await app.store.rows()
            try #require(rows.count > 60)
            let marker = rows[rows.count - 61]
            try await app.store.moveLastReadMarker(viewID: SavedView.allID, to: (marker.sortDate, marker.mergeKey))
            select(SavedView.allID, in: app)
            let desk = Desk(app: app)
            let host = Host(RootView(app: app, desk: desk, sidebar: .all),
                            size: CGSize(width: 1220, height: 800), dark: dark)
            defer { host.close() }
            let look = dark ? "dark" : "light"
            try await Task.sleep(for: .seconds(2))
            let all = try #require(host.timeline)
            func pill(in feed: TimelineScrollView) throws -> PillButton {
                try #require(feed.superview?.subviews.compactMap { $0 as? PillButton }
                    .first { $0.accessibilityIdentifier() == "unread-pill" })
            }
            #expect(desk.tally.views[SavedView.allID] == 60)
            let viewPill = try pill(in: all)
            #expect(!viewPill.isHidden)
            #expect(viewPill.title == "60 unread")
            try record(host.picture(), "mac-view-\(look)")

            let source = SavedView.serviceViewID(.bluesky)
            select(source, in: app)
            try await Task.sleep(for: .seconds(2))
            let feed = try #require(host.timeline)
            #expect(feed !== all)
            let layout = try #require((feed.documentView as? NSCollectionView)?.collectionViewLayout as? PrecomputedLayout)
            let model = try #require(layout.model)
            try #require(model.count > 20)
            let newest = feed.contentView.bounds.minY
            #expect(newest > 0)
            try record(host.picture(), "mac-source-\(look)")
            feed.contentView.scroll(to: .zero)
            feed.reflectScrolledClipView(feed.contentView)
            try await Task.sleep(for: .milliseconds(700))
            #expect(feed.contentView.bounds.minY < newest)
            let sourcePill = try pill(in: feed)
            #expect(sourcePill.isHidden)
            select(source, in: app)
            try await Task.sleep(for: .seconds(1))
            let reopened = try #require(host.timeline)
            #expect(reopened !== feed)
            #expect(abs(reopened.contentView.bounds.minY - newest) < 1)
        }
    }

    /// The timeline's edge under the toolbar, as the fade and as the line
    /// that stands in for it: with nothing scrolled, partway through a
    /// post's words, and partway through a picture.
    @Test func topEdge() async throws {
        for dark in [false, true] {
            let app = AppModel.sample(count: 400, ahead: 60)
            select(SavedView.allID, in: app)
            let host = Host(RootView(app: app, desk: Desk(app: app)), size: CGSize(width: 720, height: 500), dark: dark)
            defer { host.close() }
            try await waitForRows(app.store)
            try await Task.sleep(for: .seconds(2))
            let feed = try #require(host.timeline)
            let layout = try #require((feed.documentView as? NSCollectionView)?.collectionViewLayout as? PrecomputedLayout)
            let model = try #require(layout.model)
            let edge = try #require(feed.superview?.subviews.compactMap { $0 as? TimelineTopEdge }.first)
            let post = try #require(model.rows.indices.dropFirst().first { model.rows[$0].kind == .post && model.rows[$0].media.isEmpty })
            let picture = try #require(model.rows.indices.dropFirst().first { !model.rows[$0].media.isEmpty })
            let places: [(String, CGFloat)] = [("top", 0), ("text", model.frame(ofRow: post).minY + 50), ("picture", model.frame(ofRow: picture).maxY - 160)]
            for (place, top) in places {
                feed.contentView.scroll(to: NSPoint(x: 0, y: top - feed.contentInsets.top))
                feed.reflectScrolledClipView(feed.contentView)
                try await Task.sleep(for: .seconds(1))
                for style in [TimelineTopEdge.Style.fade, .line] {
                    edge.forcedStyle = style
                    try record(host.picture(), "mac-top-edge-\(place)-\(style)-\(dark ? "dark" : "light")")
                }
            }
        }
    }
    #endif

    private func waitForRows(_ store: InfluxStore) async throws {
        for _ in 0..<100 {
            if try await store.rows().count >= 300 { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("the sample timeline didn't load")
    }
}

/// The pictures are for looking at, and nothing compares them. A run keeps
/// them, in both looks, when `INFLUX_PICTURES` is set, as
/// scripts/today-pictures.sh does with xcodebuild's
/// `TEST_RUNNER_INFLUX_PICTURES`; any other only checks that each page draws.
private enum Pictures {
    static let areKept = ProcessInfo.processInfo.environment["INFLUX_PICTURES"] != nil
    static let looks = areKept ? [false, true] : [false]
    /// How long a page gets for what it loads as it appears.
    static let settling = Duration.milliseconds(areKept ? 800 : 50)
}

/// Attaches a picture to the test and writes it to the temporary folder,
/// printing its path, when the run keeps them.
@MainActor
private func record(_ image: CGImage?, _ name: String) throws {
    let image = try #require(image, "no picture of \(name)")
    guard Pictures.areKept else { return }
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
                                                  syncService: service))
        try await draw("settings-without-a-server", SettingsScreen(feeds: app.feeds, accounts: app.accounts, requests: SourcesRequests()))
        await service.signIn()
        try await draw("settings-signed-in", SettingsScreen(feeds: app.feeds, accounts: app.accounts, requests: SourcesRequests(),
                                                            syncService: service, selection: .plan))
        await service.subscribe()
        try await draw("settings-subscribed", SettingsScreen(feeds: app.feeds, accounts: app.accounts, requests: SourcesRequests(),
                                                             syncService: service, selection: .plan))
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

    /// Open posts whose pictures are small, tall and ordinary: each is at
    /// the left of the page, whole, and a small one isn't blown up.
    @Test func openPosts() async throws {
        #if os(iOS)
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        #endif
        let app = AppModel.sample(count: 40)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        for (name, sizes) in [("small-tall", [(106, 300)]), ("mixed", [(300, 120), (1170, 2532), (1600, 900)])] {
            let post = Item(sourceID: "seed:post", remoteID: name, kind: .post, mergeKey: name, authorName: "Ines Moreau",
                            authorHandle: "@ines", body: "A post with pictures of awkward shapes.", publishedAt: date, fetchedAt: date,
                            media: sizes.enumerated().compactMap { index, size in
                                Item.Media(kind: .image, url: "seed:image/\(name)-\(index)", width: size.0, height: size.1)
                            })
            try await draw("open-post-\(name)", ReaderPage(destination: .post(post), interactions: RowInteractions(app: app)).sheetMenus())
        }
    }

    private func draw(_ name: String, _ view: some View) async throws {
        for dark in Pictures.looks {
            let host = Host(view, size: Self.size, dark: dark)
            defer { host.close() }
            try await Task.sleep(for: Pictures.settling)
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

/// The image viewer in its Mac window: each of three pictures, the second
/// of them tall, and a post's only one. On iPhone and iPad
/// `PictureTests` takes its screenshots.
#if os(macOS)
@MainActor
@Suite(.serialized) struct ViewerPictures {
    @Test func draw() async throws {
        let media = [(1200, 900), (900, 1200), (1600, 900)].enumerated().compactMap { index, size in
            Item.Media(kind: .image, url: "seed:image/viewer-\(index)", width: size.0, height: size.1)
        }
        for (name, pictures) in [("first", PostPictures(in: media, openedAt: 0)), ("second", PostPictures(in: media, openedAt: 1)),
                                 ("last", PostPictures(in: media, openedAt: 2)), ("only", PostPictures(in: Array(media.prefix(1)), openedAt: 0))] {
            let pictures = try #require(pictures)
            for dark in [false, true] {
                let host = Host(ImageViewer(pictures) {}, size: PictureSheet.size(in: CGSize(width: 1280, height: 900)), dark: dark)
                defer { host.close() }
                try await Task.sleep(for: .milliseconds(800))
                try record(host.picture(), "mac-viewer-\(name)-\(dark ? "dark" : "light")")
            }
        }
    }
}
#endif

/// A window of one size holding the view.
@MainActor
private final class Host {
    #if os(iOS)
    private let window: UIWindow
    private let controller: UIViewController

    init(_ view: some View, size: CGSize, dark: Bool, offscreen: Bool = false) {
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

    init(_ view: some View, size: CGSize, dark: Bool, offscreen: Bool = false) {
        window = ActiveWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentViewController = NSHostingController(rootView: view)
        window.setContentSize(size)
        if offscreen {
            window.contentView?.layoutSubtreeIfNeeded()
        } else {
            window.orderFront(nil)
        }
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

#if INFLUX_TRANSLATION && DEBUG
/// Run alone with the other picture tests' opt-in environment. The Mac
/// host remains off screen, including while laying out its collection.
@MainActor
@Suite(.serialized) struct TranslationPictures {
    @Test func draw() async throws {
        guard Pictures.areKept else { return }
        #if os(iOS)
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        let device = phone ? "phone" : "ipad"
        let size = phone ? CGSize(width: 393, height: 1050) : CGSize(width: 1024, height: 1120)
        #else
        let device = "mac"
        let size = CGSize(width: 1120, height: 1000)
        #endif
        let defaults = UserDefaults.standard
        let settings = ["InfluxTranslationSample", "InfluxTranslate", "InfluxTranslationTarget",
                        "InfluxNeverTranslate", "InfluxLanguageSample", "InfluxShowScrollDiagnostics"]
        let saved = settings.map { defaults.object(forKey: $0) }
        defer { for (key, prior) in zip(settings, saved) { defaults.set(prior, forKey: key) } }
        defaults.set(true, forKey: "InfluxTranslationSample")
        defaults.set(true, forKey: "InfluxTranslate")
        defaults.set("en", forKey: "InfluxTranslationTarget")
        defaults.set("", forKey: "InfluxNeverTranslate")
        defaults.set(false, forKey: "InfluxShowScrollDiagnostics")
        let app = AppModel.sample(count: 0)
        try await TranslationSample.load(app.store)
        let rows = try await app.store.rows()
        let french = try #require(rows.first { $0.quote != nil })
        let post = try #require(try await app.store.item(id: french.id))
        app.feeds.start()
        await app.accounts.load()
        for dark in [false, true] {
            let prefix = "\(device)-\(dark ? "dark" : "light")-stand-in-"
            let jumps = TimelineJumps()
            #if os(iOS)
            let timeline = TimelineScreen(app: app, viewID: SavedView.allID, jumps: jumps, items: TimelineItems())
            #else
            let timeline = TimelineScreen(app: app, viewID: SavedView.allID, jumps: jumps, items: TimelineItems(),
                                          windowTimeline: WindowTimeline(), sourceVisit: 0)
            #endif
            let host = Host(timeline, size: size, dark: dark, offscreen: true)
            defer { host.close() }
            try await Task.sleep(for: .seconds(1))
            let controller = try #require(jumps.timeline)
            let model = controller.model
            let index = try #require(model.index(of: french.mergeKey))
            #expect(model.rows.compactMap { $0.translation?.shown }.count == 3)
            let frame = try #require(model.geometries[index].translation)
            try record(host.picture(), prefix + "timeline")
            let top = model.offsets[index] - (controller.surface?.viewportTop ?? 0)
            let point = CGPoint(x: frame.midX, y: model.offsets[index] + frame.midY)
            guard case .translation(let row, false) = controller.hit(at: point) else {
                Issue.record("The language control did not win the hit test")
                return
            }
            controller.switchTranslation(row, quote: false)
            try await Task.sleep(for: .milliseconds(600))
            #expect(model.rows[index].translation?.mode == .original)
            #expect(model.rows[index].quoteTranslation?.mode == .translated)
            #expect(abs(model.offsets[index] - (controller.surface?.viewportTop ?? 0) - top) < 1)
            try record(host.picture(), prefix + "original")

            func draw(_ view: some View, _ suffix: String, size: CGSize) async throws {
                let host = Host(view, size: size, dark: dark, offscreen: true)
                defer { host.close() }
                try await Task.sleep(for: .seconds(1))
                try record(host.picture(), prefix + suffix)
            }
            let reader = NavigationStack {
                ReaderPage(destination: .post(post), interactions: RowInteractions(app: app))
            }
            .sheetMenus()
            try await draw(reader, "opened", size: size)
            #if os(iOS)
            if phone && !dark {
                try await draw(reader.dynamicTypeSize(.accessibility5), "largest", size: CGSize(width: 393, height: 2600))
            }
            #endif
            let settingsSize = device == "phone" ? CGSize(width: 393, height: 1300) : size
            defaults.set("de,it", forKey: "InfluxNeverTranslate")
            for mode in ["on", "missing", "basic"] {
                defaults.set(mode, forKey: "InfluxLanguageSample")
                let settings = SettingsScreen(feeds: app.feeds, accounts: app.accounts, requests: SourcesRequests())
                try await draw(settings, "settings-" + mode, size: settingsSize)
            }
            defaults.set("", forKey: "InfluxNeverTranslate")
            defaults.removeObject(forKey: "InfluxLanguageSample")
        }
    }
}
#endif
