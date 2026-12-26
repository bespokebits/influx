// The Desk's sidebar (ADR 0059, influx-dev#518). Views first: All,
// Bookmarks and the saved views. All and saved views show unread counts.
// Right-click, touch and hold, or the row's "…" edits one. Then one
// row per service, which opens that service's timeline and unfolds to its
// feeds. At the foot, a flat Add menu (a view, an account or an RSS feed),
// Settings, and the sync line. Flat, neutral rows: the sources' dots are
// the only colour.
import SwiftUI
import InfluxKit

struct DeskSidebar: View {
    let app: AppModel
    let desk: Desk
    let open: (LibrarySheet) -> Void
    let showSettings: () -> Void
    @State private var expanded: Set<SourceService> = []
    @State private var deleting: SavedView?
    @State private var actions = FeedActions()

    var body: some View {
        let tally = desk.tally
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    SidebarTitle("Views")
                    viewRow("All", symbol: "square.stack", id: SavedView.allID, count: tally.views[SavedView.allID], editable: true)
                    viewRow("Bookmarks", symbol: "bookmark", id: SavedView.bookmarksID, count: nil, editable: false)
                    ForEach(app.views.saved) { view in
                        viewRow(view.name, symbol: "rectangle.stack", id: view.id, count: tally.views[view.id], editable: true)
                    }
                    if !tally.listedServices.isEmpty {
                        SidebarTitle("Sources")
                        ForEach(tally.listedServices) { service in
                            serviceRows(service, tally: tally)
                        }
                    }
                }
                .padding(.horizontal, Metrics.inset)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.never)
            // On the list alone: on the whole sidebar it would stand in for
            // the identifiers of the buttons at its foot.
            .accessibilityIdentifier("desk-sidebar")
            VStack(alignment: .leading, spacing: 0) {
                Menu {
                    AddMenuItems(open: open)
                } label: {
                    FlatLabel(title: "Add", symbol: "plus")
                }
                .menuStyle(.button)
                .buttonStyle(FlatRowStyle())
                .menuIndicator(.hidden)
                .accessibilityIdentifier("add-menu")
                Button(action: showSettings) {
                    FlatLabel(title: "Settings", symbol: "gearshape")
                }
                .buttonStyle(FlatRowStyle())
                .accessibilityIdentifier("settings-button")
                if let sync = app.sync {
                    SyncLine(sync: sync)
                }
            }
            .padding(.horizontal, Metrics.inset)
            .padding(.bottom, 8)
        }
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .background(Color.paint(Broadsheet.wash))
        .tint(Color.paint(Broadsheet.ink))
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        .navigationTitle("Influx")
        #endif
        .modifier(FeedDialogs(feeds: app.feeds, actions: actions))
        .modifier(DeleteViewConfirmation(views: app.views, view: $deleting))
    }

    private func viewRow(_ name: String, symbol: String, id: String, count: Int?, editable: Bool) -> some View {
        let saved = app.views.saved.first { $0.id == id }
        return SidebarRow(selected: app.views.selectedID == id, hasMenu: editable, select: { app.views.select(id) }) {
            Image(systemName: symbol)
                .font(.system(size: Metrics.font - 1))
                .foregroundStyle(Color.paint(Broadsheet.ink2))
                .frame(width: Metrics.mark)
                .accessibilityHidden(true)
            Text(name)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let count {
                SidebarCount(count: count)
            }
        } menu: {
            if editable {
                Button("Edit View…", systemImage: "pencil") { open(.editView(id)) }
                    .accessibilityIdentifier("edit-view")
                if let saved {
                    Button("Delete View…", systemImage: "trash", role: .destructive) { deleting = saved }
                        .accessibilityIdentifier("delete-view")
                }
            }
        }
        .accessibilityLabel(name)
        .accessibilityValue(count.map { "\($0) unread" } ?? "")
        .accessibilityIdentifier(id == SavedView.bookmarksID ? "view-bookmarks" : id == SavedView.allID ? "view-all" : "view-\(name)")
    }

    @ViewBuilder
    private func serviceRows(_ service: SourceService, tally: DeskTally) -> some View {
        let feeds = tally.serviceSources[service] ?? []
        let viewID = SavedView.serviceViewID(service)
        let isOpen = expanded.contains(service)
        SidebarRow(selected: app.views.selectedID == viewID, hasMenu: false, select: { app.views.select(viewID) }) {
            SourceDot(color: Color.paint(Broadsheet.sourceColor(tally.serviceColors[service] ?? 0)))
                .frame(width: Metrics.mark)
            Text(service.name)
                .lineLimit(1)
            Spacer(minLength: 8)
            if feeds.count > 1 {
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        if isOpen { expanded.remove(service) } else { expanded.insert(service) }
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .foregroundStyle(Color.paint(Broadsheet.ink2))
                        .frame(width: 22, height: Metrics.row)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isOpen ? "Hide feeds for \(service.name)" : "Show feeds for \(service.name)")
                .accessibilityIdentifier("expand-\(service.rawValue)")
            }
        } menu: {
            EmptyView()
        }
        .accessibilityLabel(service.name)
        .accessibilityIdentifier("sidebar-service-\(service.rawValue)")
        .accessibilityActions {
            if feeds.count > 1 {
                Button(isOpen ? "Hide Feeds" : "Show Feeds") {
                    if isOpen { expanded.remove(service) } else { expanded.insert(service) }
                }
            }
        }
        if isOpen, feeds.count > 1 {
            ForEach(feeds) { feed in
                let feedID = SavedView.sourceViewID(feed.id)
                let source = app.feeds.sources.first { $0.id == feed.id }
                SidebarRow(selected: app.views.selectedID == feedID, compact: true, hasMenu: service == .rss, select: { app.views.select(feedID) }) {
                    FeedMark(picture: source?.choices.picture, color: feed.colorIndex, size: Metrics.mark)
                        .frame(width: Metrics.mark)
                    Text(feed.title)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                } menu: {
                    if let source, service == .rss { FeedButtons(source: source, actions: actions) }
                }
                .accessibilityLabel(feed.title)
                .accessibilityIdentifier("sidebar-feed-\(feed.title)")
            }
        }
    }
}

/// The sidebar's measures, by platform: a touch target on iPad, a
/// pointer's row on the Mac.
private enum Metrics {
    #if os(iOS)
    static let font: CGFloat = 16
    static let row: CGFloat = 44
    static let compactRow: CGFloat = 38
    #else
    static let font: CGFloat = 13.5
    static let row: CGFloat = 30
    static let compactRow: CGFloat = 26
    #endif
    static let inset: CGFloat = 10
    static let mark: CGFloat = 18
}

/// "VIEWS", "SOURCES": a quiet label over a group of rows.
private struct SidebarTitle: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .tracking(0.35)
            .foregroundStyle(Color.paint(Broadsheet.ink2))
            .padding(.horizontal, 10)
            .padding(.top, 18)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct SidebarCount: View {
    let count: Int

    var body: some View {
        Text(count.formatted())
            .font(.system(size: Metrics.font - 1.5))
            .monospacedDigit()
            .foregroundStyle(Color.paint(Broadsheet.ink2))
            .accessibilityHidden(true)
    }
}

/// One selectable row: flat, with the selection a quiet grey. Its menu,
/// when it has one, opens by right-click or touch and hold, and from the
/// "…" that shows while the pointer is over the row.
private struct SidebarRow<Content: View, Actions: View>: View {
    let selected: Bool
    var compact = false
    /// Whether it has a menu: right-click, touch and hold, and "…".
    let hasMenu: Bool
    let select: () -> Void
    @ViewBuilder let content: Content
    @ViewBuilder let menu: Actions
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            content
            if hasMenu, hovering {
                Menu {
                    menu
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.paint(Broadsheet.ink2))
                        .frame(width: 24, height: 20)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More")
            }
        }
        .font(.system(size: compact ? Metrics.font - 1 : Metrics.font, weight: selected ? .semibold : .regular))
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(minHeight: compact ? Metrics.compactRow : Metrics.row)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(selected ? Color.paint(Broadsheet.selected) : .clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .onTapGesture(perform: select)
        .onHover { hovering = $0 }
        .contextMenu { if hasMenu { menu } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, select)
    }
}

/// A flat action at the sidebar's foot: a symbol and a word, no border.
private struct FlatLabel: View {
    let title: String
    let symbol: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: Metrics.font - 1, weight: .medium))
                .frame(width: Metrics.mark)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: Metrics.font, weight: .medium))
            Spacer(minLength: 0)
        }
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .padding(.horizontal, 10)
        .frame(minHeight: Metrics.row + 4)
        .contentShape(Rectangle())
    }
}

/// A flat button: nothing behind it until it is pressed.
private struct FlatRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(configuration.isPressed ? Color.paint(Broadsheet.selected) : .clear)
            )
    }
}

/// The sync status at the foot of the sidebar, where the Sync button was:
/// a click syncs now and opens the same status panel.
private struct SyncLine: View {
    let sync: Sync
    @State private var showsStatus = false

    var body: some View {
        let phase = sync.status.phase
        Button {
            sync.tapped()
            showsStatus = true
        } label: {
            HStack(spacing: 10) {
                RingMarkView(phase: phase.ring)
                    .frame(width: 14, height: 14)
                    .frame(width: Metrics.mark)
                Text(Self.text(phase, lastSynced: sync.status.lastSynced))
                    .font(.system(size: Metrics.font - 1))
                    .foregroundStyle(Color.paint(phase.isFailed ? Broadsheet.alarm : Broadsheet.ink2))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: Metrics.row + 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sync")
        .accessibilityValue(phase.spoken)
        .accessibilityIdentifier("sync-button")
        .popover(isPresented: $showsStatus) {
            SyncStatusView(sync: sync)
                .presentationCompactAdaptation(.popover)
        }
    }

    static func text(_ phase: SyncStatus.Phase, lastSynced: Date?) -> String {
        switch phase {
        case .starting: "Starting sync…"
        case .syncing: "Syncing…"
        case .synced: lastSynced.map { "Synced \($0.formatted(date: .omitted, time: .shortened))" } ?? "Synced"
        case .failed: "Couldn't sync"
        }
    }
}
