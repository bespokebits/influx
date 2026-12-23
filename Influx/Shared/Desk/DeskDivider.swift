// The strip over the pane's leading edge (ADR 0059) that drags to share the
// width between the timeline and the page.
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Laid over the pane, along its leading edge. It draws nothing: the edge
/// itself darkens while it moves (`DeskColumns`).
struct DeskDivider: View {
    /// The pane's width now.
    let paneWidth: Double
    /// Takes the pane's new width as the drag goes.
    let move: (Double) -> Void
    /// The drag ended, or the system took it over.
    let settle: () -> Void

    #if os(macOS)
    /// Narrow over the timeline, whose scroller is beside it.
    static let overTimeline = 4.0
    static let overPane = 6.0
    #else
    /// Wide enough for a finger, and short of the page's own controls.
    static let overTimeline = 12.0
    static let overPane = 16.0
    #endif
    /// How far VoiceOver's increment and decrement move it.
    private static let step = 40.0

    var body: some View {
        handle
            .frame(width: CGFloat(Self.overTimeline + Self.overPane))
            .accessibilityElement()
            .accessibilityLabel("Reading pane width")
            .accessibilityValue("\(Int(paneWidth)) points")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: move(paneWidth + Self.step)
                case .decrement: move(paneWidth - Self.step)
                @unknown default: return
                }
                settle()
            }
            .accessibilityIdentifier("desk-divider")
            .offset(x: CGFloat(-Self.overTimeline))
    }

    #if os(macOS)
    private var handle: some View {
        DividerHandle(paneWidth: paneWidth, move: move, settle: settle)
    }
    #else
    /// True while a finger drags it. It resets however the drag ends, so a
    /// drag the system cancels still settles.
    @GestureState private var dragging = false
    /// The pane's width when the drag began.
    @State private var start: Double?

    private var handle: some View {
        Color.clear
            .contentShape(Rectangle())
            // Measured in the window: the strip moves with the drag.
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .updating($dragging) { _, dragging, _ in dragging = true }
                    .onChanged { drag in
                        let from = start ?? paneWidth
                        if start == nil { start = from }
                        // The pane's trailing edge stays put, so a drag to
                        // the left widens it.
                        move(from - Double(drag.translation.width))
                    }
            )
            .onChange(of: dragging) { _, dragging in
                guard !dragging else { return }
                start = nil
                settle()
            }
    }
    #endif
}

#if os(macOS)
/// An AppKit view, so the pointer over the timeline's and the page's own
/// views is the resize pointer, and a drag never moves the window.
private struct DividerHandle: NSViewRepresentable {
    let paneWidth: Double
    let move: (Double) -> Void
    let settle: () -> Void

    func makeNSView(context: Context) -> DividerHandleView { DividerHandleView() }

    func updateNSView(_ view: DividerHandleView, context: Context) {
        view.paneWidth = paneWidth
        view.move = move
        view.settle = settle
    }
}

final class DividerHandleView: NSView {
    var paneWidth = 0.0
    var move: ((Double) -> Void)?
    var settle: (() -> Void)?
    private var start: (x: CGFloat, width: Double)?

    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        start = (event.locationInWindow.x, paneWidth)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        // The pane's trailing edge stays put, so a drag to the left widens it.
        move?(start.width + Double(start.x - event.locationInWindow.x))
    }

    override func mouseUp(with event: NSEvent) {
        guard start != nil else { return }
        start = nil
        settle?()
    }
}
#endif
