#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import Influx

/// The Mac's small sheets keep a margin around what is in them (#309): the
/// address field once ran to the sheet's edge, under its rounded corner.
@MainActor
@Test func theMacEntrySheetKeepsAMarginAroundItsField() async throws {
    let sheet = EntrySheet(title: "Add Feed", confirmTitle: "Add", confirmID: "add-feed-confirm", cancel: {}, confirm: {}) {
        TextField("Feed or site address", text: .constant(""))
        Text("That doesn't look like a web address.")
    }
    let host = NSHostingView(rootView: sheet)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderFrontRegardless()
    defer { window.close() }
    host.layoutSubtreeIfNeeded()

    let field = try #require(host.firstDescendant(NSTextField.self))
    let frame = field.convert(field.bounds, to: host)
    let margin = MacSheetMetrics.margin
    #expect(frame.minX >= margin)
    #expect(frame.maxX <= host.bounds.width - margin)
    // Clear of the top edge too, with the title above it.
    let top = host.isFlipped ? frame.minY : host.bounds.height - frame.maxY
    #expect(top >= margin)
    #expect(frame.width >= 300)
}

/// What the test sheet below shows, and what was asked of it.
@MainActor
@Observable
private final class SheetStage {
    var showsNote = false
    var confirms = 0
    var cancels = 0
}

private struct SheetHost: View {
    let stage: SheetStage

    var body: some View {
        Color.clear
            .frame(width: 720, height: 560)
            .sheet(isPresented: .constant(true)) {
                EntrySheet(title: "Add Feed", confirmTitle: "Add", confirmID: "add-feed-confirm",
                           cancel: { stage.cancels += 1 }, confirm: { stage.confirms += 1 }) {
                    TextField("Feed or site address", text: .constant("example.com"))
                        .onSubmit { stage.confirms += 1 }
                    if stage.showsNote {
                        Text("That doesn't look like a web address.")
                            .font(.footnote)
                    }
                }
            }
    }
}

/// Presented as the system presents it, the sheet is as wide as it was
/// designed, gives its field the keyboard, grows when the line under the
/// field appears, and takes Return and Esc for its two buttons.
@MainActor
@Test func theMacEntrySheetOpensFocusedGrowsForItsNoteAndTakesReturnAndEsc() async throws {
    let stage = SheetStage()
    let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 720, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: SheetHost(stage: stage))
    window.makeKeyAndOrderFront(nil)
    defer {
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        window.close()
    }
    try await wait { window.attachedSheet != nil }
    let sheet = try #require(window.attachedSheet)
    // Measure growth only after the opening animation has settled.
    var lastHeight: CGFloat = 0
    var stable = 0
    try await wait {
        stable = sheet.frame.height == lastHeight ? stable + 1 : 0
        lastHeight = sheet.frame.height
        return stable >= 2 && sheet.frame.width == 440 && sheet.firstResponder is NSTextView
    }
    try #require(stable >= 2)

    #expect(sheet.frame.width == 440)
    // A field being edited answers through its field editor.
    let editor = try #require(sheet.firstResponder as? NSTextView)
    #expect(editor.delegate is NSTextField)

    let short = sheet.frame.height
    stage.showsNote = true
    try await wait { sheet.frame.height > short }
    #expect(sheet.frame.height > short)
    let content = try #require(sheet.contentView)
    #expect(content.fittingSize.height <= sheet.frame.height)

    press(36, "\r", in: sheet)
    try await wait { stage.confirms > 0 }
    #expect(stage.confirms > 0)
    #expect(stage.cancels == 0)
    press(53, "\u{1B}", in: sheet)
    try await wait { stage.cancels > 0 }
    #expect(stage.cancels == 1)
}

/// A key press as the app hands it on: to the window's key equivalents
/// first, then to whatever has the keyboard.
@MainActor
private func press(_ keyCode: UInt16, _ characters: String, in window: NSWindow) {
    guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, characters: characters,
                                       charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)
    else { return }
    if !window.performKeyEquivalent(with: event) {
        window.sendEvent(event)
    }
}

/// Waits up to five seconds for `condition`; the caller checks it after.
@MainActor
private func wait(for condition: () -> Bool) async throws {
    for _ in 0..<50 where !condition() {
        try await Task.sleep(for: .milliseconds(100))
    }
}

private extension NSView {
    /// The first view of a kind among this one's descendants.
    func firstDescendant<V: NSView>(_ kind: V.Type) -> V? {
        for view in subviews {
            if let found = view as? V ?? view.firstDescendant(kind) { return found }
        }
        return nil
    }
}
#endif
