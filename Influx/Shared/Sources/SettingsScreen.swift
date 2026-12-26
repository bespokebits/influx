import SwiftUI
import UniformTypeIdentifiers
import InfluxKit

/// Settings (influx-dev#518): the reader's accounts, their feeds (add one
/// by address, import an OPML file, see which are having trouble),
/// everything about syncing in one section (`SyncSection`), and moving views
/// and filters between devices. Problems show as a quiet line under the
/// source, never an alert.
struct SettingsScreen: View {
    /// What the menus can ask of the screen: only to show, or to start
    /// something too.
    enum Action: Equatable {
        case show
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
    /// The views, for moving them and their filters between devices.
    var views: Views? = nil
    @Environment(\.dismiss) private var dismiss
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
                List {
                    FlatHeading(title: "Settings", id: "settings-title")
                    Section {
                        accountsHeader
                            .labelRow()
                        ForEach(accounts.accounts) { account in
                            NavigationLink {
                                AccountScreen(account: account, accounts: accounts, states: feeds.states, inbox: inbox)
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
                    Section {
                        let rssSources = feeds.sources.filter { $0.kind == .rss }
                        // All sources help distinguish one failed feed from an offline device.
                        let states = feeds.states
                        let failing = Set(FailingSources.ids(in: Array(states.values)))
                        feedsHeader(count: rssSources.count)
                            .labelRow()
                        if rssSources.isEmpty {
                            Text("No feeds yet. Add one, or import an OPML file from another reader.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .listRowSeparator(.hidden)
                        }
                        ForEach(rssSources) { source in
                            SourceRow(source: source, state: states[source.id], isFailingLong: failing.contains(source.id))
                                .flatRow()
                                // The Mac has no swipe to delete.
                                .contextMenu {
                                    Button("Remove Feed", systemImage: "trash", role: .destructive) {
                                        Task { await feeds.delete(source) }
                                    }
                                }
                        }
                        .onDelete { offsets in
                            let doomed = offsets.map { rssSources[$0] }
                            Task {
                                for source in doomed { await feeds.delete(source) }
                            }
                        }
                        if let importMessage {
                            Text(importMessage)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .listRowSeparator(.hidden)
                        }
                    }
                    .flatSection()
                    SyncSection(service: syncService)
                    if let views {
                        Section {
                            SectionLabel(title: "Views")
                                .labelRow()
                            NavigationLink {
                                ViewSettingsScreen(store: views.store)
                                    .flatBackButton()
                            } label: {
                                Label {
                                    Text("Transfer Views & Filters")
                                } icon: {
                                    Image(systemName: "arrow.left.arrow.right")
                                        .foregroundStyle(Color.paint(Broadsheet.ink))
                                }
                            }
                            .accessibilityIdentifier("views-transfer")
                            .listRowSeparator(.hidden)
                        }
                        .flatSection()
                    }
                    Section {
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
        .frame(minWidth: 520, idealWidth: 600, minHeight: 560, idealHeight: 720)
        #endif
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

    /// "Feeds" and its count, with importing and adding beside it.
    private func feedsHeader(count: Int) -> some View {
        HStack(alignment: .center, spacing: 16) {
            SectionLabel(title: "Feeds", count: count)
            Spacer()
            Button { isImporting = true } label: {
                FlatAction(title: "Import OPML", symbol: nil)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("import-opml")
            Button { isAdding = true } label: {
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
        case .addFeed?: isAdding = true
        case .importOPML?: isImporting = true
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
            SourceDot(color: Color.paint(Broadsheet.sourceColor(source.colorIndex)))
            VStack(alignment: .leading, spacing: 2) {
                Text(source.title)
                    .font(.system(size: titleSize, weight: .medium))
                    .lineLimit(1)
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
