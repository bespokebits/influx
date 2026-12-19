// The timeline stays in one place in the view tree. Only a selection
// creates a reader, which keeps its stack across changes in width.
import SwiftUI
import InfluxKit

struct DeskColumns<Timeline: View>: View {
    let desk: Desk
    @ViewBuilder let timeline: (DeskLayout.Arrangement) -> Timeline
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let open = desk.open != nil
            #if os(macOS)
            // The window has already made room, if its screen allowed it.
            let beside = min(desk.extraWidth, max(0, width - DeskLayout.minimumColumn))
            #else
            let beside = width - DeskLayout.postWidth(in: width)
            #endif
            let folded = beside < DeskLayout.narrowestPane
            let arrangement: DeskLayout.Arrangement = folded ? .folded : .desk
            let overlay = folded && open
            // Keep the timeline outside the variable set of overlay children.
            // Its controller, scroll position and cached rows must survive.
            timeline(arrangement)
                .frame(width: open && !folded ? width - beside : width)
                .frame(width: width, alignment: .leading)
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
                            .frame(width: folded ? DeskLayout.slideOverWidth(in: width) : beside)
                            .overlay(alignment: .leading) {
                                Rectangle().fill(Color.paint(Broadsheet.rule)).frame(width: 1)
                            }
                            .shadow(color: .black.opacity(folded ? 0.28 : 0), radius: 24, x: -8)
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
