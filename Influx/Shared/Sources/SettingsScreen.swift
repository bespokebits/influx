import SwiftUI
import UniformTypeIdentifiers
import InfluxKit

/// Settings (influx-dev#518): the reader's accounts, their feeds (add one
/// by address, import an OPML file, see which are having trouble),
/// and sync settings. Problems show as a quiet line under the source.
struct SettingsScreen: View {
    /// What the menus can ask of the screen: only to show, or to start
    /// something too.
    enum Action: Equatable {
        case show
        case feeds
        case addFeed
        case importOPML
    }

    let feeds: Feeds
    let accounts: Accounts
    let requests: SourcesRequests
    /// Bookmarks to Sammy Inbox, for each Sammy account's screen.
    var inbox: SammyInbox? = nil
    /// Influx Sync, in a build that names its server; nil otherwise, when
    /// the sync section says only that iCloud carries it.
    var syncService: SyncService? = nil
    @Environment(\.dismiss) private var dismiss
    enum Page: String {
        case plan = "Account and plan"
        case accounts = "Accounts"
        case feeds = "Feeds"
    }

    @ScaledMetric(relativeTo: .body) private var indexWidth: CGFloat = 300
    @State var selection: Page? = nil
    @State private var query = ""
    @State private var feedActions = FeedActions()
    @State private var isAdding = false
    @State private var isAddingMastodon = false
    @State private var isAddingBluesky = false
    @State private var isAddingSammy = false
    @State private var isImporting = false
    @State private var importMessage: String?
    #if os(macOS)
    @Environment(\.controlActiveState) private var activeState
    #endif

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                GeometryReader { geometry in
                    let wide = geometry.size.width >= indexWidth + 410
                    HStack(spacing: 0) {
                        if wide || selection == nil {
                            index(wide: wide)
                                .frame(width: wide ? indexWidth : nil)
                                .background(wide ? Color.paint(Broadsheet.wash) : paper)
                        }
                        if wide { Divider().overlay(rule) }
                        if wide || selection != nil {
                            VStack(spacing: 0) {
                                if !wide {
                                    Button("Settings", systemImage: "chevron.backward") { selection = nil }
                                        .buttonStyle(.plain)
                                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                        .padding(.horizontal, 20)
                                        .accessibilityIdentifier("settings-back")
                                }
                                detail(selection ?? .feeds)
                            }
                        }
                    }
                }
                #if os(macOS)
                // The sheet's own toolbar bar draws white whatever is behind
                // it, so the Mac's Done lives in a paper footer instead.
                Rectangle()
                    .fill(rule)
                    .frame(height: 1)
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }
                        .buttonStyle(InkButtonStyle())
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                #endif
            }
            .background(paper)
            .tint(Color.paint(Broadsheet.ink))
            // Kept for the back button; the heading in the list stands in
            // for it on screen.
            .navigationTitle("Settings")
            .toolbar(removing: .title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color.paint(Broadsheet.paper), for: .navigationBar)
            #endif
            #if os(iOS)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .buttonStyle(BarButtonStyle(confirms: true))
                }
                .sharedBackgroundVisibility(.hidden)
            }
            #endif
            .onChange(of: requests.pending, initial: true) { takeRequest() }
            #if os(macOS)
            // Only the key window takes a request, so it may arrive just after.
            .onChange(of: activeState) { takeRequest() }
            #endif
            .modifier(FeedDialogs(feeds: feeds, actions: feedActions))
            .sheet(isPresented: $isAdding) {
                AddFeedSheet(feeds: feeds)
            }
            .sheet(isPresented: $isAddingMastodon) {
                AddMastodonSheet(accounts: accounts)
            }
            .sheet(isPresented: $isAddingBluesky) {
                AddBlueskySheet(accounts: accounts)
            }
            .sheet(isPresented: $isAddingSammy) {
                // Its feeds are chosen in the sheet, so nothing opens after.
                AddSammySheet(accounts: accounts)
            }
            .task { await accounts.load() }
            .fileImporter(isPresented: $isImporting, allowedContentTypes: Self.opmlTypes) { result in
                guard case .success(let url) = result else { return }
                Task {
                    do {
                        let count = try await feeds.importOPML(at: url)
                        query = ""
                        importMessage = count == 1 ? "Imported 1 feed." : "Imported \(count) feeds."
                    } catch {
                        importMessage = "That file isn't an OPML subscription list."
                    }
                }
            }
        }
        // Paper under the sheet's own bars too, so the Mac's Done bar
        // isn't a white strip below the list.
        .presentationBackground(Color.paint(Broadsheet.paper))
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 860, minHeight: 520, idealHeight: 680)
        #else
        .presentationSizing(.page)
        #endif
    }

    private var rss: [Source] { feeds.sources.filter { $0.kind == .rss } }

    private func index(wide: Bool) -> some View {
        List {
            FlatHeading(title: "Settings", id: "settings-title")
            Section {
                SectionLabel(title: "Sync").labelRow()
                PremiumRow(service: syncService)
                destination(.plan, wide: wide, value: syncService?.servesReader == true ? "Active" : nil)
            }
            .flatSection()
            Section {
                SectionLabel(title: "Sources").labelRow()
                destination(.accounts, wide: wide, symbol: "person")
                destination(.feeds, wide: wide, symbol: "dot.radiowaves.up.forward")
            }
            .flatSection()
            Section {
                PreviewPlaceTimingRow()
                // Which build this is, so the reader can tell an update arrived.
                Text("Influx \(BuildInfo.versionLine)")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 18)
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("version-line")
            }
            .flatSection()
        }
        .flatList()
    }

    private func destination(_ page: Page, wide: Bool, symbol: String? = nil, value: String? = nil) -> some View {
        let selected = wide && (selection ?? .feeds) == page
        return Button {
            selection = page
        } label: {
            HStack {
                if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                Text(page.rawValue)
                Spacer()
                if page == .feeds, !feeds.failing.isEmpty {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(Color.paint(Broadsheet.alarm))
                        .accessibilityLabel("Feed problems")
                }
                if let value { Text(value).foregroundStyle(.secondary) }
                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6)
            .frame(minHeight: 44)
            .background(selected ? Color.paint(Broadsheet.selected) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings-\(page)")
        .flatRow()
    }

    @ViewBuilder private func detail(_ page: Page) -> some View {
        switch page {
        case .plan:
            List {
                FlatHeading(title: page.rawValue)
                SyncSection(service: syncService)
                if syncService?.servesReader == true {
                    Text("Your device checks private feeds and any beyond 500.")
                        .flatNote()
                }
            }
            .flatList()
        case .accounts:
            List {
                Section {
                    accountsHeader
                        .labelRow()
                    ForEach(accounts.accounts) { account in
                        NavigationLink {
                            AccountScreen(account: account, accounts: accounts, states: feeds.states, feeds: feeds, inbox: inbox)
                                .flatBackButton()
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 14) {
                                SourceDot(color: account.service.dotColor)
                                AccountRow(account: account, states: feeds.states)
                            }
                        }
                        .flatRow()
                    }
                    if accounts.accounts.isEmpty {
                        Text("No accounts yet.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .listRowSeparator(.hidden)
                    }
                    Text("Sign in to Bluesky and Mastodon on each device.")
                        .flatNote()
                }
                .flatSection()
            }
            .flatList()
        case .feeds:
            feedPage
        }
    }

    private var feedPage: some View {
        let sources = rss
        let states = feeds.states
        let failing = Set(FailingSources.ids(in: Array(states.values)))
        let matches = Self.matching(sources, query: query)
        let ordered = matches.sorted { first, second in
            if failing.contains(first.id) != failing.contains(second.id) { return failing.contains(first.id) }
            return first.displayTitle.localizedStandardCompare(second.displayTitle) == .orderedAscending
        }
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                feedsHeader
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Find a feed", text: $query)
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("feed-search")
                    if !query.isEmpty {
                        Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                    }
                }
                .frame(minHeight: 40)
                if let importMessage {
                    Text(importMessage).font(.footnote).foregroundStyle(.secondary)
                }
                Divider().overlay(rule)
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            List {
                if matches.isEmpty {
                    Text(sources.isEmpty ? "No feeds yet. Add one, or import an OPML file from another reader." : "No matching feeds.")
                        .flatNote()
                }
                ForEach(ordered) { source in
                    HStack {
                        SourceRow(source: source, state: states[source.id], isFailingLong: failing.contains(source.id))
                        Spacer()
                        FeedMenu(source: source, actions: feedActions)
                    }
                    .flatRow()
                    .contextMenu { FeedButtons(source: source, actions: feedActions) }
                    .swipeActions(allowsFullSwipe: false) { FeedButtons(source: source, actions: feedActions) }
                }
            }
            .flatList()
        }
    }

    static func matching(_ sources: [Source], query: String) -> [Source] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return sources }
        return sources.filter {
            $0.displayTitle.localizedStandardContains(term) || $0.url?.localizedStandardContains(term) == true
        }
    }

    /// "Accounts", with a flat Add Account menu beside it.
    private var accountsHeader: some View {
        HStack(alignment: .center) {
            SectionLabel(title: "Accounts")
            Spacer()
            Menu {
                Button("Bluesky") { isAddingBluesky = true }
                    .accessibilityIdentifier("add-bluesky")
                Button("Mastodon") { isAddingMastodon = true }
                    .accessibilityIdentifier("add-mastodon")
                Button("Connect Sammy") { isAddingSammy = true }
                    .accessibilityIdentifier("add-sammy")
            } label: {
                FlatAction(title: "Add Account", symbol: "plus")
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityIdentifier("add-account")
        }
    }

    private var feedsHeader: some View {
        let heading = Text("Feeds").font(.title.bold()).accessibilityAddTraits(.isHeader)
        return ViewThatFits(in: .horizontal) {
            HStack {
                heading
                Spacer()
                feedCommands
            }
            VStack(alignment: .leading) {
                heading
                feedCommands
            }
        }
    }

    private var feedCommands: some View {
        HStack(spacing: 16) {
            Button { isImporting = true } label: {
                FlatAction(title: "Import OPML", symbol: nil)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("import-opml")
            Button { query = ""; isAdding = true } label: {
                FlatAction(title: "Add Feed", symbol: "plus")
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("add-feed")
        }
    }

    private var rule: Color { .paint(Broadsheet.rule) }
    private var paper: Color { .paint(Broadsheet.paper) }

    /// Starts what a menu asked for, in the key window only, so
    /// other windows leave it alone.
    private func takeRequest() {
        #if os(macOS)
        guard activeState == .key else { return }
        #endif
        switch requests.pending {
        case .feeds?: selection = .feeds
        case .addFeed?:
            selection = .feeds
            query = ""
            isAdding = true
        case .importOPML?:
            selection = .feeds
            query = ""
            isImporting = true
        // It shows already.
        case .show?: break
        case nil: return
        }
        requests.pending = nil
    }

    /// Declared in Info.plist (UTImportedTypeDeclarations), so the picker
    /// knows .opml files as XML with a proper icon.
    private static let opmlTypes: [UTType] = [UTType(importedAs: "org.opml.opml", conformingTo: .xml), .xml]
}

/// Asks for Settings to open, and maybe start an action, from the menus.
@MainActor @Observable
final class SourcesRequests {
    var pending: SettingsScreen.Action?
    /// Windows showing the timeline, which act on `pending`. On the Mac
    /// the menu stays after the last one closes.
    var openWindows = 0

    /// Asks for `action`, which the key timeline window takes. Brings that
    /// window forward first, or calls `openWindow` when none is open.
    func ask(_ action: SettingsScreen.Action, openWindow: () -> Void) {
        pending = action
        #if os(macOS)
        if bringWindowForward() { return }
        #endif
        if openWindows == 0 { openWindow() }
    }

    #if os(macOS)
    /// The Desk of the timeline window last in front.
    @ObservationIgnored weak var desk: Desk?

    /// Makes the timeline window key when it is minimised, or behind a
    /// video or the About panel: only the key window takes a request.
    /// False with no window to bring.
    private func bringWindowForward() -> Bool {
        guard let window = desk?.window, window.isVisible || window.isMiniaturized else { return false }
        // A sheet has the keyboard for its window.
        var front = window
        while let sheet = front.attachedSheet { front = sheet }
        guard !front.isKeyWindow else { return true }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.orderFront(nil)
        front.makeKey()
        return true
    }
    #endif
}

/// File > Add Feed… and Import OPML…, which open Settings, and a window
/// for it when none is open.
struct SourcesCommands: Commands {
    let requests: SourcesRequests
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Add Feed…") { request(.addFeed) }
                .keyboardShortcut("n")
            Button("Import OPML…") { request(.importOPML) }
                .keyboardShortcut("i", modifiers: [.command, .shift])
        }
    }

    private func request(_ action: SettingsScreen.Action) {
        requests.ask(action) { openWindow(id: InfluxApp.windowID) }
    }
}

#if os(macOS)
/// Influx > Settings… (⌘,), where every Mac app has it. It opens the same
/// screen as Settings in the sidebar.
struct SettingsCommands: Commands {
    let app: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                app.sourcesRequests.ask(.show) { openWindow(id: InfluxApp.windowID) }
            }
            .keyboardShortcut(",")
            // With no library there is nothing to set, only the error.
            .disabled(app.storeError != nil)
        }
    }
}
#endif

struct SourceRow: View {
    let source: Source
    let state: SourceFetchState?
    /// Whether its problem has lasted over a day, which the row says
    /// plainly instead of quietly.
    var isFailingLong = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            FeedMark(picture: source.displayPicture, color: source.displayColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(source.displayTitle)
                    .font(.system(size: titleSize, weight: .medium))
                    .lineLimit(2)
                if let problem = state?.problem, isFailingLong, let since = state?.problemSince {
                    Label("\(problem.message), since \(since.formatted(.dateTime.month(.abbreviated).day().hour().minute()))", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(Color.paint(Broadsheet.alarm))
                } else if let problem = state?.problem {
                    Text(problem.message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if let address = source.url {
                    Text(Self.site(of: address))
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    // Sized for the design, and scaled with the reader's text size.
    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var titleSize: CGFloat = 18
    #else
    @ScaledMetric(relativeTo: .body) private var titleSize: CGFloat = 16
    #endif

    /// The site a feed comes from, "avclub.com", which says more at a
    /// glance than the whole address.
    static func site(of address: String) -> String {
        guard let host = URL(string: address)?.host(), !host.isEmpty else { return address }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

/// A source's coloured dot.
struct SourceDot: View {
    let color: Color

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .accessibilityHidden(true)
    }
}

/// A flat action: a symbol and a word, in ink, no border (influx-dev#518).
struct FlatAction: View {
    let title: String
    let symbol: String?

    var body: some View {
        HStack(spacing: 5) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.footnote.weight(.semibold))
                    .accessibilityHidden(true)
            }
            Text(title)
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .frame(minHeight: 32)
        .contentShape(Rectangle())
    }
}

extension Accounts.Account.Service {
    /// The dot an account and its add button carry.
    var dotColor: Color {
        switch self {
        case .bluesky: .paint(Broadsheet.sourceColor(0))
        case .mastodon: .paint(Broadsheet.sourceColor(1))
        case .sammy: .paint(Broadsheet.sourceColor(5))
        }
    }
}

struct AddFeedSheet: View {
    let feeds: Feeds
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var error: String?
    @State private var isWorking = false

    var body: some View {
        EntrySheet(title: "Add Feed", confirmTitle: "Add", confirmID: "add-feed-confirm", isWorking: isWorking,
                   canConfirm: !address.trimmingCharacters(in: .whitespaces).isEmpty,
                   cancel: { dismiss() }, confirm: add) {
            TextField("Feed or site address", text: $address)
                .autocorrectionDisabled()
                #if os(iOS)
                .textContentType(.URL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
                .accessibilityIdentifier("feed-address")
                .onSubmit(add)
            if let error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("add-feed-error")
            }
        }
    }

    private func add() {
        guard !isWorking else { return }
        isWorking = true
        error = nil
        Task {
            defer { isWorking = false }
            do {
                try await feeds.add(address)
                dismiss()
            } catch {
                self.error = addFeedMessage(for: error)
            }
        }
    }
}
