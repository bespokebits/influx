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

    @State private var name = ""
    @State private var isAddingFilter = false
    @State private var choosesSources = false
    @State private var deleting: SavedView?

    private var view: SavedView? { views.saved.first { $0.id == viewID } }
    private var isAll: Bool { viewID == SavedView.allID }

    var body: some View {
        FlatSheet(title: isAll ? "All" : view?.name ?? "View", confirmTitle: "Done", confirmID: "views-done", confirm: { dismiss() }) {
            if isAll {
                Section {
                    SectionLabel(title: "Sources")
                        .labelRow()
                    Text("All shows every source, always. Its name and sources can't change, but it can have filters of its own.")
                        .flatNote()
                        .accessibilityIdentifier("all-sources-fixed")
                }
                .flatSection()
            } else if let view {
                NameSection(name: $name, fieldID: "view-name") { rename(view) }
                Section {
                    Button { choosesSources = true } label: {
                        HStack {
                            SectionLabel(title: "Sources")
                            Spacer()
                            Image(systemName: "chevron.forward").foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("choose-view-sources")
                }
                .flatSection()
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
                    Button(role: .destructive) { deleting = view } label: {
                        Text("Delete View…")
                            .foregroundStyle(Color.paint(Broadsheet.alarm))
                    }
                    .padding(.top, 14)
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("delete-view")
                }
                .flatSection()
            }
        }
        .onAppear { name = view?.name ?? "" }
        .onDisappear { if let view { rename(view) } }
        .sheet(isPresented: $choosesSources) {
            FlatSheet(title: "Sources", confirmTitle: "Done", confirmID: "sources-done", confirm: { choosesSources = false }) {
                if let view {
                    SourcePicker(sources: feeds.sources, selected: Set(view.sourceIDs)) { sourceID, shown in
                        Task { await views.set(source: sourceID, shown: shown, in: viewID) }
                    } setAll: { sourceIDs in
                        Task { await views.set(sources: sourceIDs, in: viewID) }
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 440, minHeight: 480)
            #endif
        }
        .sheet(isPresented: $isAddingFilter) {
            AddFilterSheet(views: views, viewID: viewID)
        }
        .modifier(DeleteViewConfirmation(views: views, view: $deleting, deleted: { dismiss() }))
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 480, minHeight: 480, idealHeight: 620)
        #endif
    }

    private func rename(_ view: SavedView) {
        guard name != view.name else { return }
        let name = name
        Task { await views.rename(view.id, to: name) }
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

/// A view's name, straight on paper over a hairline.
private struct NameSection: View {
    @Binding var name: String
    let fieldID: String
    var submit: () -> Void = {}

    var body: some View {
        Section {
            SectionLabel(title: "Name")
                .labelRow()
            TextField("Name", text: $name, prompt: .placeholder("Name"))
                .textFieldStyle(.plain)
                .accessibilityIdentifier(fieldID)
                .onSubmit(submit)
                .padding(.top, 4)
                .padding(.bottom, 12)
                // Drawn here: a section's last row has no hairline of its own.
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(Color.paint(Broadsheet.rule))
                        .frame(height: 1)
                }
                .listRowSeparator(.hidden)
        }
        .flatSection()
    }
}

/// The sources to show in a view, one switch each, accounts' sources first,
/// with Select All, or Select None once every source is on.
private struct SourcePicker: View {
    let sources: [Source]
    let selected: Set<String>
    let set: @MainActor @Sendable (_ sourceID: String, _ shown: Bool) -> Void
    let setAll: @MainActor @Sendable (_ sourceIDs: Set<String>) -> Void

    @State private var query = ""

    /// Every source is on. A source deleted since the view was made may
    /// still be in `selected`, so this counts only the sources listed.
    private var allSelected: Bool {
        !sources.isEmpty && sources.allSatisfy { selected.contains($0.id) }
    }

    var body: some View {
        Section {
            HStack {
                SectionLabel(title: "Sources")
                Spacer()
                if !sources.isEmpty {
                    Button { setAll(allSelected ? [] : Set(sources.map(\.id))) } label: {
                        FlatAction(title: allSelected ? "Select None" : "Select All", symbol: nil)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("select-all-sources")
                }
            }
            .labelRow()
            if sources.isEmpty {
                Text("Add feeds or accounts in Settings first.")
                    .flatNote()
            }
            if sources.count > 12 || !query.isEmpty {
                TextField("Find a source", text: $query)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("view-source-search")
                    .flatRow()
            }
            ForEach(ordered) { source in
                FlatToggle(isOn: Binding(get: { selected.contains(source.id) }, set: { set(source.id, $0) })) {
                    HStack(alignment: .firstTextBaseline, spacing: 14) {
                        SourceDot(color: Color.paint(Broadsheet.sourceColor(source.displayColor)))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.displayTitle)
                            Text(source.kindName)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityIdentifier("source-\(source.id)")
                .flatRow()
            }
        }
        .flatSection()
    }

    private var ordered: [Source] {
        SettingsScreen.matching(sources, query: query).sorted { ($0.kind == .rss ? 1 : 0, $0.displayTitle.lowercased(), $0.id) < ($1.kind == .rss ? 1 : 0, $1.displayTitle.lowercased(), $1.id) }
    }
}

struct NewViewSheet: View {
    let views: Views
    let feeds: Feeds
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var selection: Set<String> = []

    var body: some View {
        FlatSheet(title: "New View", confirmTitle: "Add", confirmID: "new-view-confirm",
                  canConfirm: !name.trimmingCharacters(in: .whitespaces).isEmpty && !selection.isEmpty,
                  cancel: { dismiss() }, confirm: add) {
            NameSection(name: $name, fieldID: "new-view-name")
            SourcePicker(sources: feeds.sources, selected: selection) { sourceID, shown in
                if shown { selection.insert(sourceID) } else { selection.remove(sourceID) }
            } setAll: { sourceIDs in
                selection = sourceIDs
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 480, minHeight: 480, idealHeight: 620)
        #endif
    }

    private func add() {
        Task {
            if let view = await views.add(name: name, sourceIDs: selection.sorted()) {
                // A new view is one the reader wants to see.
                views.select(view.id)
            }
            dismiss()
        }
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
            HStack {
                SectionLabel(title: title)
                Spacer()
                if let add {
                    Button(action: add) { FlatAction(title: "Add Filter", symbol: "plus") }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("add-filter")
                }
            }
            .labelRow()
            ForEach(views.filters(for: viewID)) { filter in
                FilterRow(filter: filter) { enabled in
                    var changed = filter
                    changed.isEnabled = enabled
                    Task { await views.save(changed) }
                }
                .flatRow()
                .flatContextMenu([
                    FlatMenuItem(id: "delete-filter", title: "Delete Filter", symbol: "trash", destructive: true) {
                        Task { await views.delete(filter) }
                    }
                ])
            }
            .onDelete { offsets in
                let doomed = offsets.map { views.filters(for: viewID)[$0] }
                Task { for filter in doomed { await views.delete(filter) } }
            }
            Text("Rows whose text matches are hidden. Keywords match whole words, ignoring case and accents. Switching off an author shows their posts here again; a mute or block on Bluesky or Mastodon stays until you undo it there.")
                .flatNote()
        }
        .flatSection()
    }
}

private struct FilterRow: View {
    let filter: ContentFilter
    let setEnabled: @MainActor @Sendable (Bool) -> Void

    var body: some View {
        FlatToggle(isOn: Binding(get: { filter.isEnabled }, set: setEnabled)) {
            VStack(alignment: .leading, spacing: 2) {
                Text(filter.pattern)
                    .font(filter.match == .regex ? .body.monospaced() : .body)
                Text(filter.match.name)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("filter-\(filter.pattern)")
    }
}

private extension ContentFilter.Match {
    var name: String {
        switch self {
        case .keyword: "Keyword"
        case .regex: "Regular expression"
        case .author: "Muted or blocked author"
        }
    }
}

struct AddFilterSheet: View {
    let views: Views
    /// The view the filter hides rows in.
    let viewID: String
    @Environment(\.dismiss) private var dismiss
    @State private var pattern = ""
    @State private var match: ContentFilter.Match = .keyword

    private var filter: ContentFilter { ContentFilter(pattern: pattern, match: match, viewID: viewID) }

    var body: some View {
        FlatSheet(title: "Add Filter", confirmTitle: "Add", confirmID: "add-filter-confirm", canConfirm: filter.isValid,
                  cancel: { dismiss() }, confirm: add) {
            Section {
                let words = match == .regex ? "Regular expression" : "Word or phrase"
                TextField(words, text: $pattern, prompt: .placeholder(words))
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("filter-pattern")
                    .listRowSeparator(.hidden, edges: .top)
                    .flatRow()
                FlatPicker(title: "Match", selection: $match,
                           options: [(.keyword, "Keyword"), (.regex, "Regular Expression")])
                    .accessibilityIdentifier("filter-match")
                    .flatRow()
                Text("Hides matching rows in \(views.name(of: viewID)).")
                    .flatNote()
                if match == .regex, !pattern.isEmpty, !filter.isValid {
                    Text("That isn't a valid regular expression.")
                        .flatNote()
                        .accessibilityIdentifier("filter-error")
                }
            }
            .flatSection()
        }
        #if os(macOS)
        .frame(width: 440, height: 320)
        #endif
    }

    private func add() {
        let filter = filter
        Task {
            await views.save(filter)
            dismiss()
        }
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
    case sources
    case newView
    case editView(String)
    case addFeed
    case chooseAccount
    case addAccount(Accounts.Account.Service)

    var id: Self { self }
}

/// The Desk's Add button uses the same destinations as the phone.
@MainActor
func addMenuItems(open: @escaping @MainActor (LibrarySheet) -> Void) -> [FlatMenuItem] {
    [
        .init(id: "new-view", title: "New View", symbol: "rectangle.stack") { open(.newView) },
        .init(id: "add-account", title: "Add Account", symbol: "person.crop.circle.badge.plus") { open(.chooseAccount) },
        .init(id: "add-rss-feed", title: "Add RSS Feed", symbol: "dot.radiowaves.up.forward") { open(.addFeed) }
    ]
}

/// The phone menu and Desk sidebar use the same badges and service dots.
extension DeskTally {
    func visibleUnread(for viewID: String) -> Int? {
        guard viewID != SavedView.bookmarksID, let count = views[viewID], count > 0 else { return nil }
        return count
    }

    func serviceDot(for service: SourceService, fallback: Int = 0) -> Int {
        switch service {
        case .rss: 6
        case .sammy: 5
        case .bluesky, .mastodon: serviceColors[service] ?? fallback
        }
    }
}

/// The iPhone's view menu, in the strip above the timeline: switch views,
/// sources or feeds, add a view, an account or a feed, or edit the view
/// shown.
struct ViewMenu: View {
    let views: Views
    /// The reader's sources, for a service's or one feed's timeline.
    let sources: [Source]
    let desk: Desk
    let settings: @MainActor () -> Void
    let open: @MainActor (LibrarySheet) -> Void

    var body: some View {
        FlatMenuButton(items: {
            Self.items(selected: views.selectedID, name: views.selectedName, saved: views.saved,
                       sources: sources, tally: desk.tally, settings: settings, open: open, select: { views.select($0) })
        }) {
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

    static func items(selected: String, name: String, saved: [SavedView], sources: [Source], tally: DeskTally,
                      settings: @escaping @MainActor () -> Void, open: @escaping @MainActor (LibrarySheet) -> Void,
                      select: @escaping @MainActor (String) -> Void) -> [FlatMenuItem] {
        var rows = [
            FlatMenuItem(id: "settings-button", title: "Settings", symbol: "gearshape", action: settings),
            FlatMenuItem(id: "new-view", title: "New View", symbol: "rectangle.stack", startsSection: true) { open(.newView) }
        ]
        if selected == SavedView.allID || saved.contains(where: { $0.id == selected }) {
            rows.append(.init(id: "edit-view", title: "Edit \(name)…", symbol: "pencil") { open(.editView(selected)) })
        }
        rows.append(.init(id: "add-rss-feed", title: "Add RSS Feed", symbol: "dot.radiowaves.up.forward") { open(.addFeed) })
        rows.append(.init(id: "add-account", title: "Add Account", symbol: "person.crop.circle.badge.plus") { open(.chooseAccount) })

        func view(_ id: String, _ title: String, _ symbol: String) -> FlatMenuItem {
            .init(id: "view-\(id)", title: title, symbol: symbol, selected: selected == id,
                  unread: tally.visibleUnread(for: id),
                  startsSection: id == SavedView.allID) { select(id) }
        }
        rows.append(view(SavedView.allID, "All", "square.stack"))
        rows.append(view(SavedView.bookmarksID, "Bookmarks", "bookmark"))
        for savedView in saved { rows.append(view(savedView.id, savedView.name, "rectangle.stack")) }

        let groups = Dictionary(grouping: sources) { SourceService($0.kind) }
        var first = true
        for service in SourceService.allCases {
            guard let group = groups[service], let source = group.first else { continue }
            let id = SavedView.serviceViewID(service)
            let title = service == .rss && group.count == 1 ? source.choices.title ?? service.name : service.name
            rows.append(.init(id: "menu-service-\(service.rawValue)", title: title,
                              dot: tally.serviceDot(for: service, fallback: source.displayColor),
                              selected: selected == id, startsSection: first) { select(id) })
            first = false
        }
        if !sources.isEmpty {
            rows.append(.init(id: "all-sources", title: "All sources…", symbol: "magnifyingglass") { open(.sources) })
        }
        return rows
    }
}

/// Choose the provider once, then replace the chooser in the same sheet.
/// The provider's own Cancel or completion dismisses that sheet.
struct AccountChooser: View {
    let accounts: Accounts
    var sammyTitle = "Sammy"
    @Environment(\.dismiss) private var dismiss
    @State private var service: Accounts.Account.Service?

    var body: some View {
        switch service {
        case .bluesky: AddBlueskySheet(accounts: accounts)
        case .mastodon: AddMastodonSheet(accounts: accounts)
        case .sammy: AddSammySheet(accounts: accounts)
        case nil:
            FlatSheet(title: "Add Account", confirmTitle: "Cancel", confirmID: "account-cancel", confirm: { dismiss() }) {
                Section {
                    choice(.bluesky, "Bluesky")
                    choice(.mastodon, "Mastodon")
                    choice(.sammy, sammyTitle)
                }
                .flatSection()
            }
            #if os(macOS)
            .frame(width: 420, height: 340)
            #endif
        }
    }

    private func choice(_ choice: Accounts.Account.Service, _ title: String) -> some View {
        Button { service = choice } label: {
            HStack(spacing: 12) {
                SourceDot(color: choice.dotColor)
                Text(title)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("add-\(choice)")
        .flatRow()
    }
}

/// Individual timelines stay searchable, even for libraries with hundreds of feeds.
struct SourceList: View {
    let views: Views
    let feeds: Feeds
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List {
                FlatHeading(title: "All sources")
                TextField("Find a source", text: $query)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("source-search")
                    .flatRow()
                let sources = SettingsScreen.matching(feeds.sources, query: query)
                if sources.isEmpty { Text("No matching sources.").flatNote() }
                ForEach(SourceService.allCases, id: \.self) { service in
                    let group = sources.filter { SourceService($0.kind) == service }
                    if !group.isEmpty {
                        Section {
                            SectionLabel(title: service.name).labelRow()
                            ForEach(group.sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }) { source in
                                Button {
                                    views.select(SavedView.sourceViewID(source.id))
                                    dismiss()
                                } label: {
                                    SourceRow(source: source, state: feeds.states[source.id])
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .flatRow()
                            }
                        }
                        .flatSection()
                    }
                }
            }
            .flatList()
            .background(Color.paint(Broadsheet.paper))
            .paperBar()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.buttonStyle(BarButtonStyle(confirms: true))
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .tint(Color.paint(Broadsheet.ink))
        .presentationBackground(Color.paint(Broadsheet.paper))
    }
}
