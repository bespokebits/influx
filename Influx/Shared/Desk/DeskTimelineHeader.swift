// The timeline's header in the Desk on iPad (ADR 0059), where the window has
// no toolbar: the view's name and how much is ahead, with Find, and the
// sidebar's button while the sidebar is hidden. The Mac shows the same in
// its window's toolbar.
import SwiftUI

struct DeskTimelineHeader: View {
    let title: String
    let subtitle: String
    let showsSidebarButton: Bool
    let showSidebar: () -> Void
    let find: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if showsSidebarButton {
                Button("Show Sidebar", systemImage: "sidebar.leading", action: showSidebar)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("show-sidebar")
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 20, weight: .semibold, design: .serif))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
                    .lineLimit(1)
                    .accessibilityIdentifier("ahead-line")
            }
            Spacer(minLength: 8)
            Button("Find in Timeline", systemImage: "magnifyingglass", action: find)
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .accessibilityIdentifier("find-button")
        }
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .padding(.leading, 20)
        .padding(.trailing, 16)
        .frame(height: 64)
        .background(Color.paint(Broadsheet.paper))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.paint(Broadsheet.rule)).frame(height: 1)
        }
    }
}
