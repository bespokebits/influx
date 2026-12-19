// The Desk beside its sidebar (ADR 0059): the timeline at its fixed width,
// then the spine and the reading pane; or, in a space too narrow for both,
// the timeline with the pane folded to a tab on the trailing edge. The
// timeline stays in one place in the view tree through every change here,
// and its width never changes, so its rows are never laid out again.
import SwiftUI
import InfluxKit

struct DeskColumns<Timeline: View>: View {
    let desk: Desk
    let viewName: String
    /// The timeline column, for the arrangement shown.
    @ViewBuilder let timeline: (DeskLayout.Arrangement) -> Timeline
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let arrangement = Self.arrangement(width: width)
            let folded = arrangement != .desk
            ZStack(alignment: .trailing) {
                HStack(spacing: 0) {
                    timeline(arrangement)
                        .frame(width: DeskLayout.timelineWidth + (folded ? 0 : DeskLayout.spineWidth))
                        // Folded, the timeline sits in the middle of what the
                        // tab leaves.
                        .padding(.leading, folded ? max(0, (width - DeskLayout.tabWidth - DeskLayout.timelineWidth) / 2) : 0)
                    Spacer(minLength: 0)
                    if folded {
                        FoldedTab(desk: desk)
                            .frame(width: DeskLayout.tabWidth)
                    }
                }
                // Under the slid-out pane the timeline and the tab can't be
                // reached by VoiceOver either: a row activated there would
                // replace the page being read. The backdrop's action goes
                // back to them.
                .accessibilityHidden(folded && desk.slidOver)
                if folded && desk.slidOver {
                    backdrop
                }
                pane(width: width, folded: folded)
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: desk.slidOver)
            .onChange(of: arrangement, initial: true) { _, arrangement in
                desk.arrangement = arrangement
                if arrangement != .folded { desk.slidOver = false }
            }
        }
    }

    /// The window's arrangement, never the phone's: the Desk shows only in
    /// a window at least `DeskLayout.narrowestDesk` wide, and the Mac
    /// window is never narrower.
    static func arrangement(width: Double) -> DeskLayout.Arrangement {
        let arrangement = DeskLayout.arrangement(width: width)
        return arrangement == .phone ? .folded : arrangement
    }

    /// The reading pane, in one place in the view tree whatever the
    /// arrangement, so the pages pushed in it and where they were scrolled
    /// to are kept when the window crosses a breakpoint (an iPad turning
    /// round, a window resized) and while the folded pane is slid back.
    /// Open, it fills the space beside the timeline. Folded, it slides out
    /// over the timeline and, slid back, waits past the trailing edge.
    private func pane(width: Double, folded: Bool) -> some View {
        let paneWidth = folded ? DeskLayout.slideOverWidth(in: width) : DeskLayout.paneWidth(in: width)
        let shown = !folded || desk.slidOver
        return ReadingPane(desk: desk, viewName: viewName)
            .frame(width: paneWidth)
            .overlay(alignment: .leading) {
                Rectangle().fill(Color.paint(Broadsheet.rule)).frame(width: 1)
                    .opacity(folded ? 1 : 0)
            }
            .shadow(color: .black.opacity(folded && desk.slidOver ? 0.28 : 0), radius: 24, x: -8)
            .offset(x: shown ? 0 : paneWidth + 32)
            .allowsHitTesting(shown)
            .accessibilityHidden(!shown)
    }

    /// The strip of timeline the slid-out pane leaves: a tap there slides
    /// the pane back; the page stays open on the tab.
    private var backdrop: some View {
        Color.black.opacity(0.12)
            .contentShape(Rectangle())
            .onTapGesture { desk.slidOver = false }
            .accessibilityLabel("Back to the timeline")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { desk.slidOver = false }
            .transition(.opacity)
    }
}

/// The folded pane on the trailing edge: what it holds, written up the tab.
/// A tap or click slides the pane out over the timeline.
private struct FoldedTab: View {
    let desk: Desk

    var body: some View {
        Button {
            desk.slidOver = true
        } label: {
            ZStack {
                Color.paint(Broadsheet.ink)
                Text(label)
                    .font(.system(size: 12, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(Color.paint(Broadsheet.paper))
                    .lineLimit(1)
                    .fixedSize()
                    .rotationEffect(.degrees(90))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .hoverEffect(.highlight)
        #endif
        .help("Show the Reader")
        .accessibilityLabel("Reader")
        .accessibilityValue(label)
        .accessibilityHint("Slides the Reader out over the timeline")
        .accessibilityIdentifier("desk-tab")
    }

    private var label: String {
        if let open = desk.open { return "Reader · \(open.title)" }
        let ahead = desk.tally.ahead.articleCount
        return ahead == 0 ? "Reader" : "Reader · \(ahead.formatted()) article\(ahead == 1 ? "" : "s") ahead"
    }
}
