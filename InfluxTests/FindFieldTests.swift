#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import Influx

/// Find's field in the Mac's toolbar: ⌘F and a click open Find, typing
/// searches, and Esc closes it.
@MainActor
@Suite(.serialized) struct FindFieldTests {
    // A unit-test window has no SwiftUI WindowGroup to install the Desk's
    // toolbar. Give the real FindField a visible AppKit item in this window.
    // MacFindTests exercises the actual Desk and its menu in the running app.
    private final class FieldWindow: NSWindow, NSToolbarDelegate {
        let item = NSToolbarItem(itemIdentifier: .init("find"))

        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [item.itemIdentifier]
        }

        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [item.itemIdentifier]
        }

        func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                     willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
            identifier == item.itemIdentifier ? item : nil
        }
    }

    private func open(_ find: TimelineFind, inToolbar: Bool) -> FieldWindow {
        let window = FieldWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600),
                                 styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let field = FindField(find: find).frame(width: 260)
        if inToolbar {
            let toolbar = NSToolbar(identifier: .init("FindFieldTests"))
            toolbar.displayMode = .iconOnly
            window.item.view = NSHostingView(rootView: field)
            toolbar.delegate = window
            window.toolbar = toolbar
            toolbar.isVisible = true
        } else {
            window.contentViewController = NSHostingController(rootView: field.padding(20))
        }
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func wait(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<40 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    @Test(arguments: [false, true])
    func findTakesTheKeyboardAndEscGivesItBack(inToolbar: Bool) async throws {
        let find = TimelineFind(jumps: TimelineJumps())
        let window = open(find, inToolbar: inToolbar)
        defer { window.close() }
        try #require(try await wait { find.field?.window === window })
        window.makeFirstResponder(nil)
        find.cancel()
        try #require(window.firstResponder as? NSTextView == nil)
        find.begin()
        #expect(try await wait { window.firstResponder is NSTextView })
        let editor = try #require(window.firstResponder as? NSTextView)
        #expect(find.field?.currentEditor() === editor)
        editor.insertText("layout", replacementRange: editor.selectedRange())
        #expect(try await wait { find.query == "layout" && find.showsResults })
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(try await wait { !find.isPresented && find.query.isEmpty })
        #expect(try await wait { !(window.firstResponder is NSTextView) })
    }

    /// Without ⌘F first: the field taking the keyboard is what opens Find.
    @Test func typingInTheFieldOpensFind() async throws {
        let find = TimelineFind(jumps: TimelineJumps())
        let window = open(find, inToolbar: false)
        defer { window.close() }
        try #require(try await wait { find.field?.window === window })
        window.makeFirstResponder(nil)
        find.cancel()
        let field = try #require(find.field)
        #expect(window.makeFirstResponder(field))
        #expect(try await wait { find.isPresented })
    }

    /// A window that opens gives the keyboard to the timeline, not to Find.
    @Test func aNewWindowDoesNotOpenFind() async throws {
        let find = TimelineFind(jumps: TimelineJumps())
        let window = open(find, inToolbar: true)
        defer { window.close() }
        try #require(try await wait { find.field?.window === window })
        // The keyboard would go to it just after it appears.
        for _ in 0..<10 {
            #expect(!find.isPresented)
            #expect(!(window.firstResponder is NSTextView))
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
#endif
