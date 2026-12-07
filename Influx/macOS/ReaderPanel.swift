// The Reader on the Mac: a panel that slides in over the right of the
// timeline, inside the main window. It used to be a sheet, which is a second
// window tied to the main one, and a drag that started on a sheet moved both
// windows in jumps. The panel is part of the main window, so it moves with
// it. The timeline under it keeps its width, so opening and closing the
// panel never lays the rows out again. Its leading edge drags to make it
// wider or narrower, and the width it is left at is the one it opens at next.
import AppKit
import SwiftUI
import InfluxKit

/// The panel's view: the SwiftUI Reader, hosted, with a shadow off its
/// leading edge. `TimelineViewController` places it and slides it in and out.
@MainActor
final class ReaderPanel: NSView {
    /// The width it takes in a wide window until the reader drags it to
    /// another; a narrow window gives it less.
    static let width: CGFloat = 780
    /// The narrowest a drag of its edge makes it: the narrowest a Reader
    /// page lays out at.
    static let minWidth: CGFloat = 480
    /// The most of the window it takes. A drag stops there, so it never
    /// pushes the window wider.
    static let maxShare: CGFloat = 0.62
    private static let widthKey = "InfluxReaderPanelWidth"
    /// Unit tests keep nothing, so one test's drag can't reach another.
    private static var defaults: UserDefaults? { AppSettings.isUnitTestHost ? nil : .standard }

    /// The width it opens at: the last one the reader dragged it to.
    static var preferredWidth: CGFloat {
        get {
            let stored = defaults?.double(forKey: widthKey) ?? 0
            return stored > 0 ? max(minWidth, CGFloat(stored)) : width
        }
        set { defaults?.set(Double(newValue), forKey: widthKey) }
    }

    /// The constraint that holds its width, set by whoever places it.
    var widthConstraint: NSLayoutConstraint?
    /// How far past its leading edge the shadow reaches, so a closed panel
    /// can be moved wholly out of sight.
    static let shadowReach: CGFloat = 40

    private let state: ReaderPanelState

    /// The page it opened on, before any page pushed on top.
    var root: ReaderDestination { state.root }

    init(root: ReaderDestination, interactions: RowInteractions, close: @escaping () -> Void) {
        state = ReaderPanelState(root: root)
        super.init(frame: .zero)
        let hosting = NSHostingView(rootView: ReaderPanelContent(state: state, interactions: interactions, close: close))
        // Its pages set navigation titles and the iOS sheet's toolbar items:
        // none of them is the main window's, so none reaches its title or
        // toolbar. The panel's own header shows the title instead.
        hosting.sceneBridgingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
            hosting.topAnchor.constraint(equalTo: topAnchor),
            hosting.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        let handle = ReaderPanelEdge { [weak self] in self?.frame.width ?? 0 } resize: { [weak self] in
            self?.setWidth($0)
        } end: { [weak self] in
            if let self, let width = widthConstraint?.constant { Self.preferredWidth = width }
        }
        handle.translatesAutoresizingMaskIntoConstraints = false
        addSubview(handle)
        NSLayoutConstraint.activate([
            handle.leadingAnchor.constraint(equalTo: leadingAnchor),
            handle.widthAnchor.constraint(equalToConstant: ReaderPanelEdge.width),
            handle.topAnchor.constraint(equalTo: topAnchor),
            handle.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        wantsLayer = true
        let edge = NSShadow()
        edge.shadowColor = NSColor.black.withAlphaComponent(0.3)
        edge.shadowBlurRadius = 24
        edge.shadowOffset = NSSize(width: -8, height: 0)
        shadow = edge
        setAccessibilityIdentifier("reader-panel")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Sets its width, kept between `minWidth` and `maxShare` of the view
    /// it is in, so a drag never pushes the window wider.
    func setWidth(_ proposed: CGFloat) {
        guard let widthConstraint, let container = superview else { return }
        let most = max(Self.minWidth, (container.bounds.width * Self.maxShare).rounded(.down))
        widthConstraint.constant = min(max(proposed.rounded(), Self.minWidth), most)
    }

    /// Shows another post or article in the open panel, from its first page.
    func show(_ root: ReaderDestination) {
        state.root = root
    }
}

/// The strip along the panel's leading edge that drags it wider or
/// narrower, with the left-right resize pointer over it.
@MainActor
private final class ReaderPanelEdge: NSView {
    static let width: CGFloat = 8
    private let current: () -> CGFloat
    private let resize: (CGFloat) -> Void
    private let end: () -> Void
    private var start: (x: CGFloat, width: CGFloat)?

    init(current: @escaping () -> CGFloat, resize: @escaping (CGFloat) -> Void, end: @escaping () -> Void) {
        self.current = current
        self.resize = resize
        self.end = end
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        start = (event.locationInWindow.x, current())
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        // The panel's trailing edge stays put, so a drag to the left widens it.
        resize(start.width + start.x - event.locationInWindow.x)
    }

    override func mouseUp(with event: NSEvent) {
        guard start != nil else { return }
        start = nil
        end()
    }
}

@MainActor @Observable
private final class ReaderPanelState {
    var root: ReaderDestination

    init(root: ReaderDestination) {
        self.root = root
    }
}

private struct ReaderPanelContent: View {
    let state: ReaderPanelState
    let interactions: RowInteractions
    let close: () -> Void

    var body: some View {
        // A new root starts a new stack, with nothing pushed on it.
        ReaderPanelStack(root: state.root, interactions: interactions, close: close)
            .id(state.root.identity)
    }
}

private struct ReaderPanelStack: View {
    let root: ReaderDestination
    let interactions: RowInteractions
    let close: () -> Void
    @State private var path: [ReaderDestination] = []

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Color.paint(Broadsheet.rule)).frame(height: 1)
            NavigationStack(path: $path) {
                ReaderPage(destination: root, interactions: interactions)
                    .navigationDestination(for: ReaderDestination.self) {
                        ReaderPage(destination: $0, interactions: interactions)
                    }
            }
        }
        .background(Color.paint(Broadsheet.paper))
        .overlay(alignment: .leading) {
            Rectangle().fill(Color.paint(Broadsheet.rule)).frame(width: 1)
        }
        // A video played from the Reader stops with it.
        .onDisappear { VideoPlayback.stop() }
    }

    private var header: some View {
        HStack(spacing: 4) {
            if !path.isEmpty {
                Button { path.removeLast() } label: {
                    Image(systemName: "chevron.left").frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .keyboardShortcut("[", modifiers: .command)
                .help("Back")
                .accessibilityLabel("Back")
            }
            Text((path.last ?? root).title)
                .font(.system(size: 12, weight: .semibold))
                .tracking(1)
                .textCase(.uppercase)
                .lineLimit(1)
                .padding(.leading, path.isEmpty ? 8 : 0)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            Button(action: close) {
                Image(systemName: "xmark").frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .keyboardShortcut(.cancelAction)
            .help("Close (Esc)")
            .accessibilityLabel("Close")
            .accessibilityIdentifier("thread-done")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .padding(.horizontal, 12)
        .frame(height: 44)
    }
}
