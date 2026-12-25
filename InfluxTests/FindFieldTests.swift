#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import Influx

/// Find's field in the Mac's toolbar: ⌘F and a click open Find, typing
/// searches, and Esc closes it.
@MainActor
@Suite(.serialized) struct FindFieldTests {
    private func open(_ find: TimelineFind) async throws -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: FindField(find: find).frame(width: 260).padding(20))
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(300))
        window.makeFirstResponder(nil)
        find.cancel()
        try await Task.sleep(for: .milliseconds(200))
        return window
    }

    private func wait(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<40 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    @Test func findTakesTheKeyboardAndEscGivesItBack() async throws {
        let find = TimelineFind(jumps: TimelineJumps())
        let window = try await open(find)
        defer { window.close() }
        find.begin()
        #expect(try await wait { window.firstResponder is NSTextView })
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText("layout", replacementRange: editor.selectedRange())
        #expect(try await wait { find.query == "layout" && find.showsResults })
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(try await wait { !find.isPresented && find.query.isEmpty })
        #expect(try await wait { !(window.firstResponder is NSTextView) })
    }

    /// Without ⌘F first: the field taking the keyboard is what opens Find.
    @Test func typingInTheFieldOpensFind() async throws {
        let find = TimelineFind(jumps: TimelineJumps())
        let window = try await open(find)
        defer { window.close() }
        var views = [try #require(window.contentView)]
        var field: NSTextField?
        while let view = views.popLast() {
            if let found = view as? NSTextField, found.isEditable { field = found }
            views.append(contentsOf: view.subviews)
        }
        #expect(window.makeFirstResponder(try #require(field)))
        #expect(try await wait { find.isPresented })
    }

    /// A window that opens gives the keyboard to the timeline, not to Find.
    @Test func aNewWindowDoesNotOpenFind() async throws {
        let app = AppModel.sample(count: 40, ahead: 10)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: RootView(app: app, desk: Desk(app: app)))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        // The field is a toolbar item's, outside the content view.
        func field() -> NSTextField? {
            var views = window.toolbar?.items.compactMap(\.view) ?? []
            while let view = views.popLast() {
                if let found = view as? NSTextField, found.isEditable { return found }
                views.append(contentsOf: view.subviews)
            }
            return nil
        }
        _ = try await wait { field() != nil }
        try #require(field() != nil)
        // The keyboard would go to it just after it appears.
        for _ in 0..<10 {
            #expect(!(window.firstResponder is NSTextView))
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
#endif
