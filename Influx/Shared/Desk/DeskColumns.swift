// The timeline stays in one place in the view tree. Only a selection
// creates a reader, which keeps its stack across changes in width.
import SwiftUI
import InfluxKit

struct DeskColumns<Timeline: View>: View {
    let desk: Desk
    /// The timeline, given what the window shows and, on iPad, how wide
    /// its posts are.
    @ViewBuilder let timeline: (DeskLayout.Arrangement, Double?) -> Timeline
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let width = Double(geometry.size.width)
            let open = desk.open != nil
            #if os(macOS)
            // The window has already made room, if its screen allowed it.
            let standard = Double(desk.extraWidth)
            let posts: Double? = nil
            #else
            let standard = width - DeskLayout.postWidth(in: width)
            let posts: Double? = DeskLayout.postWidth(in: width, chosen: desk.paneWidth)
            #endif
            let beside = DeskLayout.paneWidth(in: width, chosen: desk.paneWidth, standard: standard)
            let folded = beside == nil
            let pane = beside ?? DeskLayout.slideOverWidth(in: width, chosen: desk.overlayWidth)
            let arrangement: DeskLayout.Arrangement = folded ? .folded : .desk
            let overlay = folded && open
            // Keep the timeline outside the variable set of overlay children.
            // Its controller, scroll position and cached rows must survive.
            timeline(arrangement, posts)
                .frame(width: CGFloat(open && !folded ? width - pane : width))
                .frame(width: CGFloat(width), alignment: .leading)
                .accessibilityHidden(overlay)
                .overlay(alignment: .trailing) {
                    if overlay {
                        Color.black.opacity(0.12)
                            .contentShape(Rectangle())
                            .onTapGesture { desk.close() }
                            .accessibilityLabel("Back to the timeline")
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAction { desk.close() }
                            .transition(.opacity)
                    }
                    if open {
                        ReadingPane(desk: desk)
                            .frame(width: CGFloat(pane))
                            .overlay(alignment: .leading) {
                                Rectangle().fill(Color.paint(desk.dividerMoves ? Broadsheet.ink : Broadsheet.rule))
                                    .frame(width: desk.dividerMoves ? 3 : 1)
                            }
                            .shadow(color: .black.opacity(folded ? 0.28 : 0), radius: 24, x: -8)
                            .overlay(alignment: .leading) {
                                DeskDivider(paneWidth: pane, move: { desk.moveDivider(to: $0, in: width) },
                                            settle: { desk.settleDivider() })
                            }
                            .transition(.move(edge: .trailing))
                    }
                }
                .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: overlay)
                .onChange(of: arrangement, initial: true) { _, arrangement in
                    desk.arrangement = arrangement
                }
        }
    }
}
