// The Reader on the Mac: a panel that slides in over the right of the
// timeline, inside the main window. It used to be a sheet, which is a second
// window tied to the main one, and a drag that started on a sheet moved both
// windows in jumps. The panel is part of the main window, so it moves with
// it. The timeline under it keeps its width, so opening and closing the
// panel never lays the rows out again.
import AppKit
import SwiftUI
import InfluxKit

/// The panel's view: the SwiftUI Reader, hosted, with a shadow off its
/// leading edge. `TimelineViewController` places it and slides it in and out.
@MainActor
final class ReaderPanel: NSView {
    /// The width it takes in a wide window; a narrow one gives it less.
    static let width: CGFloat = 780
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
        wantsLayer = true
        let edge = NSShadow()
        edge.shadowColor = NSColor.black.withAlphaComponent(0.3)
        edge.shadowBlurRadius = 24
        edge.shadowOffset = NSSize(width: -8, height: 0)
        shadow = edge
        setAccessibilityIdentifier("reader-panel")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows another post or article in the open panel, from its first page.
    func show(_ root: ReaderDestination) {
        state.root = root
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
