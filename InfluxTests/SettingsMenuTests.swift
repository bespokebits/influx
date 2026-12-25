// Influx > Settings… on the Mac: it is in the menu, and opens the one
// Settings sheet whatever state the timeline window is in.
#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import Influx

@MainActor
@Suite(.serialized) struct SettingsMenuTests {
    /// Stands in for the timeline window, without needing the test app to
    /// be in front.
    private final class StageWindow: NSWindow {
        var key = false
        var minimised = false
        var timesMadeKey = 0
        override var isKeyWindow: Bool { key }
        override var isMiniaturized: Bool { minimised }
        override func deminiaturize(_ sender: Any?) { minimised = false }
        override func makeKey() {
            key = true
            timesMadeKey += 1
        }
        @objc func hasKeyAppearance() -> Bool { key }
    }

    private func stage() -> (StageWindow, Desk, AppModel) {
        let app = AppModel.sample(count: 40)
        let window = StageWindow(contentRect: NSRect(x: 80, y: 80, width: 1010, height: 800),
                                 styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return (window, Desk(app: app), app)
    }

    @Test func settingsIsInTheAppMenuWithItsShortcut() throws {
        let menu = try #require(NSApplication.shared.mainMenu?.items.first?.submenu)
        let items = menu.items.filter { $0.title == "Settings…" }
        #expect(items.count == 1)
        let item = try #require(items.first)
        #expect(item.keyEquivalent == ",")
        #expect(item.keyEquivalentModifierMask == .command)
        #expect(item.isEnabled)
    }

    @Test func withNoWindowItOpensOne() {
        let requests = SourcesRequests()
        var opened = 0
        requests.ask(.show) { opened += 1 }
        #expect(opened == 1)
        #expect(requests.pending == .show)
    }

    @Test(arguments: [false, true])
    func aWindowBehindOrMinimisedComesForwardAndNoSecondOneOpens(minimised: Bool) {
        let (window, desk, _) = stage()
        defer { window.close() }
        desk.window = window
        window.minimised = minimised
        if !minimised { window.orderFront(nil) }
        let requests = SourcesRequests()
        requests.desk = desk
        requests.openWindows = 1
        var opened = 0
        requests.ask(.show) { opened += 1 }
        #expect(window.timesMadeKey == 1)
        #expect(!window.isMiniaturized)
        // In front already: nothing to bring.
        requests.ask(.show) { opened += 1 }
        #expect(window.timesMadeKey == 1)
        #expect(opened == 0)
    }

    @Test func theKeyWindowShowsOneSettingsSheet() async throws {
        let (window, desk, app) = stage()
        window.key = true
        window.contentViewController = NSHostingController(rootView: RootView(app: app, desk: desk))
        window.setContentSize(NSSize(width: 1010, height: 800))
        window.orderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        try await SyncServiceTests.eventually { desk.window != nil && app.sourcesRequests.openWindows == 1 }
        #expect(window.attachedSheet == nil)

        app.sourcesRequests.ask(.show) { Issue.record("Opened a second window") }
        try await SyncServiceTests.eventually { window.attachedSheet != nil }
        let sheet = try #require(window.attachedSheet)
        #expect(app.sourcesRequests.pending == nil)

        app.sourcesRequests.ask(.show) { Issue.record("Opened a second window") }
        try await Task.sleep(for: .milliseconds(500))
        #expect(window.attachedSheet === sheet)
        #expect(window.sheets.count == 1)
        #expect(sheet.attachedSheet == nil)
    }
}
#endif
