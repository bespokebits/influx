import SwiftUI
import InfluxKit

/// One view's editor (influx-dev#518): a view owns the sources it shows and
/// the filters that hide rows in it. All always shows every source and
/// can't be renamed or deleted, but has filters of its own. Changes save as
/// they're made.
struct ViewEditorSheet: View {
    let views: Views
    let feeds: Feeds
    let viewID: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ViewEditor(views: views, feeds: feeds, viewID: viewID, close: { dismiss() })
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .buttonStyle(BarButtonStyle(confirms: true))
                            .accessibilityIdentifier("views-done")
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
        }
        .tint(Color.paint(Broadsheet.ink))
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 480, minHeight: 480, idealHeight: 620)
        #endif
    }
}

/// Asks before deleting a view, which takes its filters and its place with
/// it.
struct DeleteViewConfirmation: ViewModifier {
    let views: Views
    @Binding var view: SavedView?
    var deleted: () -> Void = {}

    func body(content: Content) -> some View {
        content.flatConfirmation(
            "Delete \(view?.name ?? "this view")?",
            isPresented: Binding(get: { view != nil }, set: { if !$0 { view = nil } }),
            message: "Its filters go with it. Your sources and posts stay.",
            confirm: "Delete View", confirmID: "delete-view-confirm"
        ) { [view = self.view] in
            guard let view else { return }
            Task {
                await views.delete(view)
                deleted()
            }
        }
    }
}

private struct ViewEditor: View {
    let views: Views
    let feeds: Feeds
    let viewID: String
    let close: () -> Void
    @State private var name = ""
    @State private var isAddingFilter = false
    @State private var deleting: SavedView?

    private var view: SavedView? { views.saved.first { $0.id == viewID } }
    private var isAll: Bool { viewID == SavedView.allID }

    var body: some View {
        Form {
            if isAll {
                Section("Sources") {
                    Text("All shows every source, always. Its name and sources can't change, but it can have filters of its own.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("all-sources-fixed")
                }
            } else if let view {
                Section("Name") {
                    TextField("Name", text: $name)
                        .accessibilityIdentifier("view-name")
                        .onSubmit { rename(view) }
                }
                SourcePicker(sources: feeds.sources, selected: Set(view.sourceIDs)) { sourceID, shown in
                    Task { await views.set(source: sourceID, shown: shown, in: viewID) }
                } setAll: { sourceIDs in
                    Task { await views.set(sources: sourceIDs, in: viewID) }
                }
            }
            FilterSection(title: "Filters", views: views, viewID: viewID) { isAddingFilter = true }
            // Filters made for every view before filters belonged to a
            // view. They still hide rows everywhere, so they stay where
            // they can be switched off or deleted.
            if isAll, !views.filters(for: nil).isEmpty {
                FilterSection(title: "Filters in every view", views: views, viewID: nil, add: nil)
            }
            if let view, !isAll {
                Section {
                    Button("Delete View…", systemImage: "trash", role: .destructive) { deleting = view }
                        .accessibilityIdentifier("delete-view")
                }
            }
        }
        .formStyle(.grouped)
        .flatButtons()
        .navigationTitle(isAll ? "All" : view?.name ?? "View")
        .onAppear { name = view?.name ?? "" }
        .onDisappear { if let view { rename(view) } }
        .sheet(isPresented: $isAddingFilter) {
            AddFilterSheet(views: views, viewID: viewID)
        }
        .modifier(DeleteViewConfirmation(views: views, view: $deleting, deleted: close))
    }

    private func rename(_ view: SavedView) {
        guard name != view.name else { return }
        let name = name
        Task { await views.rename(view.id, to: name) }
    }
}

/// The sources to show in a view, one switch each, accounts' sources first,
/// with Select All, or Select None once every source is on.
private struct SourcePicker: View {
    let sources: [Source]
    let selected: Set<String>
    let set: @MainActor @Sendable (_ sourceID: String, _ shown: Bool) -> Void
    let setAll: @MainActor @Sendable (_ sourceIDs: Set<String>) -> Void

    /// Every source is on. A source deleted since the view was made may
    /// still be in `selected`, so this counts only the sources listed.
    private var allSelected: Bool {
        !sources.isEmpty && sources.allSatisfy { selected.contains($0.id) }
    }

    var body: some View {
        Section {
            if sources.isEmpty {
                Text("Add feeds or accounts in Settings first.")
                    .foregroundStyle(.secondary)
            }
            ForEach(ordered) { source in
                Toggle(isOn: Binding(get: { selected.contains(source.id) }, set: { set(source.id, $0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.title)
                        Text(source.kindName)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("source-\(source.id)")
            }
        } header: {
            HStack {
                Text("Sources")
                Spacer()
                if !sources.isEmpty {
                    Button(allSelected ? "Select None" : "Select All") {
                        setAll(allSelected ? [] : Set(sources.map(\.id)))
                    }
                    .buttonStyle(.borderless)
                    .font(.footnote)
                    .textCase(nil)
                    .accessibilityIdentifier("select-all-sources")
                }
            }
        }
    }

    private var ordered: [Source] {
        sources.sorted { ($0.kind == .rss ? 1 : 0, $0.title.lowercased(), $0.id) < ($1.kind == .rss ? 1 : 0, $1.title.lowercased(), $1.id) }
    }
}

struct NewViewSheet: View {
    let views: Views
    let feeds: Feeds
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var selection: Set<String> = []

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Name", text: $name)
                        .accessibilityIdentifier("new-view-name")
                }
                SourcePicker(sources: feeds.sources, selected: selection) { sourceID, shown in
                    if shown { selection.insert(sourceID) } else { selection.remove(sourceID) }
                } setAll: { sourceIDs in
                    selection = sourceIDs
                }
            }
            .formStyle(.grouped)
            .navigationTitle("New View")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .buttonStyle(BarButtonStyle())
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        Task {
                            if let view = await views.add(name: name, sourceIDs: selection.sorted()) {
                                // A new view is one the reader wants to see.
                                views.select(view.id)
                            }
                            dismiss()
                        }
                    }
                    .buttonStyle(BarButtonStyle(confirms: true))
                    .accessibilityIdentifier("new-view-confirm")
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || selection.isEmpty)
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 420)
        #endif
    }
}

/// The filters that apply to one view, or with nil to every view.
private struct FilterSection: View {
    let title: String
    let views: Views
    let viewID: String?
    /// Adds a filter; nil where none can be added.
    let add: (() -> Void)?

    var body: some View {
        Section {
            ForEach(views.filters(for: viewID)) { filter in
                FilterRow(filter: filter) { enabled in
                    var changed = filter
                    changed.isEnabled = enabled
                    Task { await views.save(changed) }
                }
                .contextMenu {
                    Button("Delete Filter", systemImage: "trash", role: .destructive) {
                        Task { await views.delete(filter) }
                    }
                }
            }
            .onDelete { offsets in
                let doomed = offsets.map { views.filters(for: viewID)[$0] }
                Task { for filter in doomed { await views.delete(filter) } }
            }
            if let add {
                Button("Add Filter", systemImage: "plus", action: add)
                    .accessibilityIdentifier("add-filter")
            }
        } header: {
            Text(title)
        } footer: {
            Text("Rows whose text matches are hidden. Keywords match whole words, ignoring case and accents.")
        }
    }
}

private struct FilterRow: View {
    let filter: ContentFilter
    let setEnabled: @MainActor @Sendable (Bool) -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { filter.isEnabled }, set: setEnabled)) {
            VStack(alignment: .leading, spacing: 2) {
                Text(filter.pattern)
                    .font(filter.match == .regex ? .body.monospaced() : .body)
                Text(filter.match == .regex ? "Regular expression" : "Keyword")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("filter-\(filter.pattern)")
    }
}

private struct AddFilterSheet: View {
    let views: Views
    /// The view the filter hides rows in.
    let viewID: String
    @Environment(\.dismiss) private var dismiss
    @State private var pattern = ""
    @State private var match: ContentFilter.Match = .keyword

    private var filter: ContentFilter { ContentFilter(pattern: pattern, match: match, viewID: viewID) }

    var body: some View {
        NavigationStack {
            Form {
                TextField(match == .regex ? "Regular expression" : "Word or phrase", text: $pattern)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .accessibilityIdentifier("filter-pattern")
                FlatPicker(title: "Match", selection: $match,
                           options: [(.keyword, "Keyword"), (.regex, "Regular Expression")])
                .accessibilityIdentifier("filter-match")
                Text("Hides matching rows in \(views.name(of: viewID)).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if match == .regex, !pattern.isEmpty, !filter.isValid {
                    Text("That isn't a valid regular expression.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("filter-error")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Add Filter")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .buttonStyle(BarButtonStyle())
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let filter = filter
                        Task {
                            await views.save(filter)
                            dismiss()
                        }
                    }
                    .buttonStyle(BarButtonStyle(confirms: true))
                    .accessibilityIdentifier("add-filter-confirm")
                    .disabled(!filter.isValid)
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 260)
        #endif
    }
}

extension Source {
    /// What kind of source it is, under its name.
    var kindName: String {
        switch kind {
        case .rss: "RSS feed"
        case .mastodonHome: "Mastodon home"
        case .mastodonList: "Mastodon list"
        case .blueskyFollowing: "Bluesky following"
        case .blueskyFeed: "Bluesky feed"
        case .sammyFeed: "Sammy feed"
        }
    }
}

/// What the sidebar's and the iPhone menu's actions open (influx-dev#518).
enum LibrarySheet: Identifiable, Hashable {
    case newView
    case editView(String)
    case addFeed
    case addAccount(Accounts.Account.Service)

    var id: String {
        switch self {
        case .newView: "new-view"
        case let .editView(viewID): "edit-\(viewID)"
        case .addFeed: "add-feed"
        case let .addAccount(service): "add-\(service.name)"
        }
    }
}

/// The items of the Add menu: a view, an account or an RSS feed.
struct AddMenuItems: View {
    let open: (LibrarySheet) -> Void

    var body: some View {
        Button("New View", systemImage: "rectangle.stack") { open(.newView) }
            .accessibilityIdentifier("new-view")
        Menu("Add Account", systemImage: "person.crop.circle.badge.plus") {
            Button("Bluesky") { open(.addAccount(.bluesky)) }
                .accessibilityIdentifier("add-bluesky")
            Button("Mastodon") { open(.addAccount(.mastodon)) }
                .accessibilityIdentifier("add-mastodon")
            Button("Sammy") { open(.addAccount(.sammy)) }
                .accessibilityIdentifier("add-sammy")
        }
        .accessibilityIdentifier("add-account")
        Button("Add RSS Feed", systemImage: "dot.radiowaves.up.forward") { open(.addFeed) }
            .accessibilityIdentifier("add-rss-feed")
    }
}

/// The iPhone's view menu, in the strip above the timeline: switch views,
/// sources or feeds, add a view, an account or a feed, or edit the view
/// shown.
struct ViewMenu: View {
    let views: Views
    /// The reader's sources, for a service's or one feed's timeline.
    let sources: [Source]
    let open: (LibrarySheet) -> Void

    /// Each service the reader has a source on, in the sidebar's order,
    /// with its sources by name.
    private var services: [(service: SourceService, sources: [Source])] {
        let grouped = Dictionary(grouping: sources) { SourceService($0.kind) }
        return SourceService.allCases.compactMap { service in
            grouped[service].map { (service, $0.sorted { ($0.title.localizedLowercase, $0.id) < ($1.title.localizedLowercase, $1.id) }) }
        }
    }

    var body: some View {
        Menu {
            Picker("View", selection: Binding(get: { views.selectedID }, set: { views.select($0) })) {
                Label("All", systemImage: "square.stack").tag(SavedView.allID)
                Label("Bookmarks", systemImage: "bookmark").tag(SavedView.bookmarksID)
                    .accessibilityIdentifier("view-bookmarks")
                ForEach(views.saved) { view in
                    Label(view.name, systemImage: "rectangle.stack").tag(view.id)
                }
            }
            .pickerStyle(.inline)
            if !services.isEmpty {
                Section("Sources") {
                    ForEach(services, id: \.service) { entry in
                        let service = entry.service
                        if entry.sources.count > 1 {
                            Menu(service.name) {
                                Button("All \(service.name)") { views.select(SavedView.serviceViewID(service)) }
                                Divider()
                                ForEach(entry.sources) { source in
                                    Button(source.title) { views.select(SavedView.sourceViewID(source.id)) }
                                }
                            }
                            .accessibilityIdentifier("menu-service-\(service.rawValue)")
                        } else {
                            Button(service.name) { views.select(SavedView.serviceViewID(service)) }
                                .accessibilityIdentifier("menu-service-\(service.rawValue)")
                        }
                    }
                }
            }
            Section {
                Menu("Add", systemImage: "plus") {
                    AddMenuItems(open: open)
                }
                .accessibilityIdentifier("add-menu")
                if views.selectedID == SavedView.allID || views.saved.contains(where: { $0.id == views.selectedID }) {
                    Button("Edit \(views.selectedName)…", systemImage: "pencil") { open(.editView(views.selectedID)) }
                        .accessibilityIdentifier("edit-view")
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(views.selectedName)
                    .font(.system(size: 19, weight: .semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
            }
            .foregroundStyle(Color.paint(Broadsheet.ink))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("views-menu")
        .accessibilityLabel("View")
        .accessibilityValue(views.selectedName)
    }
}
