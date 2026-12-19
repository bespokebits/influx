// The Desk's sidebar (ADR 0059). It holds what the Mac toolbar's View
// menu, Sources button and Sync button held: the views, each with its
// count ahead of its own place; one row per service, with its count ahead
// of the All view's place; Add Source; and the sync status at the foot.
import SwiftUI
import InfluxKit

struct DeskSidebar: View {
    let app: AppModel
    let desk: Desk
    let showSources: () -> Void
    let editViews: () -> Void

    var body: some View {
        let tally = desk.tally
        List(selection: Binding(get: { app.views.selectedID }, set: { if let id = $0 { app.views.selectedID = id } })) {
            Section("Views") {
                viewRow("All", id: SavedView.allID, count: tally.views[SavedView.allID])
                viewRow("Bookmarks", id: SavedView.bookmarksID, count: nil)
                    .accessibilityIdentifier("view-bookmarks")
                ForEach(app.views.saved) { view in
                    viewRow(view.name, id: view.id, count: tally.views[view.id])
                }
                Button("Edit Views & Filters…", systemImage: "slider.horizontal.3", action: editViews)
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
                    .accessibilityIdentifier("edit-views")
            }
            Section("Sources") {
                ForEach(tally.listedServices) { service in
                    Button(action: showSources) {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(Color.paint(Broadsheet.sourceColor(tally.serviceColors[service] ?? 0)))
                                .frame(width: 8, height: 8)
                            Text(service.name)
                            Spacer(minLength: 8)
                            Text((tally.services[service] ?? 0).formatted())
                                .font(.system(size: 13))
                                .monospacedDigit()
                                .foregroundStyle(Color.paint(Broadsheet.ink2))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(service.name), \(tally.services[service] ?? 0) ahead")
                    .accessibilityHint("Opens Sources")
                    .accessibilityIdentifier("sidebar-service-\(service.rawValue)")
                }
                Button("Add Source", systemImage: "plus", action: showSources)
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
                    .accessibilityIdentifier("sources-button")
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(Color.paint(Broadsheet.wash))
        .tint(Color.paint(Broadsheet.ink))
        .safeAreaInset(edge: .bottom) {
            if let sync = app.sync {
                SyncLine(sync: sync)
            }
        }
        #if os(iOS)
        .navigationTitle("Influx")
        #endif
        .accessibilityIdentifier("desk-sidebar")
    }

    private func viewRow(_ name: String, id: String, count: Int?) -> some View {
        HStack {
            Text(name)
            Spacer(minLength: 8)
            if let count {
                Text(count.formatted())
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
            }
        }
        .tag(id)
        .accessibilityElement(children: .combine)
        .accessibilityValue(count.map { "\($0) ahead" } ?? "")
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
            HStack(spacing: 8) {
                RingMarkView(phase: phase.ring)
                    .frame(width: 16, height: 16)
                Text(Self.text(phase, lastSynced: sync.status.lastSynced))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.paint(phase.isFailed ? Broadsheet.alarm : Broadsheet.ink2))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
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
