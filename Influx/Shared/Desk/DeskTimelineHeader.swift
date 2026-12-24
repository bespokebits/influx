// The timeline's header in the Desk on iPad (ADR 0059), where the window has
// no toolbar: the view's name and how much is ahead, with Find, and the
// sidebar's button while the sidebar is hidden. The Mac shows the same in
// its window's toolbar. Flat buttons, as in the sidebar (influx-dev#518).
import SwiftUI

struct DeskTimelineHeader: View {
    let title: String
    /// How much is ahead; nil where there is no count.
    let subtitle: String?
    let showsSidebarButton: Bool
    let showSidebar: () -> Void
    let find: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if showsSidebarButton {
                Button("Show Sidebar", systemImage: "sidebar.leading", action: showSidebar)
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .accessibilityIdentifier("show-sidebar")
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 19, weight: .semibold))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("timeline-title")
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.paint(Broadsheet.ink2))
                        .lineLimit(1)
                        .accessibilityIdentifier("ahead-line")
                }
            }
            Spacer(minLength: 8)
            Button(action: find) {
                Label("Find", systemImage: "magnifyingglass")
                    .labelStyle(.titleAndIcon)
                    .font(.system(size: 15, weight: .medium))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Find in Timeline")
            .accessibilityIdentifier("find-button")
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .padding(.leading, 20)
        .padding(.trailing, 16)
        .frame(height: 62)
        .background(Color.paint(Broadsheet.paper))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.paint(Broadsheet.rule)).frame(height: 1)
        }
    }
}
