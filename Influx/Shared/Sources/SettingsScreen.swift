import SwiftUI
import UniformTypeIdentifiers
import InfluxKit

/// Settings (influx-dev#518): the reader's accounts, their feeds (add one
/// by address, import an OPML file, see which are having trouble), Influx
/// Premium, and moving views and filters between devices. Problems show as a
/// quiet line under the source, never an alert.
struct SettingsScreen: View {
    /// What the File menu can ask the screen to start.
    enum Action: Equatable {
        case addFeed
        case importOPML
    }

    let feeds: Feeds
    let accounts: Accounts
    let requests: SourcesRequests
    /// Bookmarks to Sammy Inbox, for each Sammy account's screen.
    var inbox: SammyInbox? = nil
    /// Influx Sync, in a build that names its server; nil, and no section,
    /// otherwise.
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
                    header
                    Section {
                        accountsHeader
                            .modifier(LabelRow(rule: rule))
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
                            .listRowSeparatorTint(rule)
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                        }
                        if accounts.accounts.isEmpty {
                            Text("No accounts yet.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .listRowSeparator(.hidden)
                        }
                    }
                    .listSectionSeparator(.hidden)
                    .listRowBackground(paper)
                    Section {
                        feedsHeader
                            .modifier(LabelRow(rule: rule))
                        if rssSources.isEmpty {
                            Text("No feeds yet. Add one, or import an OPML file from another reader.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .listRowSeparator(.hidden)
                        }
                        ForEach(rssSources) { source in
                            SourceRow(source: source, state: feeds.states[source.id], isFailingLong: failing.contains(source.id))
                                .listRowSeparatorTint(rule)
                                .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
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
                        if let syncService {
                            FeedUpdatesToggle(service: syncService)
                                .padding(.vertical, 4)
                                .listRowSeparator(.hidden)
                        }
                    }
                    .listSectionSeparator(.hidden)
                    .listRowBackground(paper)
                    if let syncService {
                        SyncServiceSection(service: syncService)
                    }
                    if let views {
                        Section {
                            SectionLabel(title: "Views")
                                .modifier(LabelRow(rule: rule))
                            NavigationLink {
                                ViewSettingsScreen(store: views.store)
                                    .flatBackButton()
                            } label: {
                                Label("Transfer Views & Filters", systemImage: "arrow.left.arrow.right")
                            }
                            .accessibilityIdentifier("views-transfer")
                            .listRowSeparator(.hidden)
                        }
                        .listSectionSeparator(.hidden)
                        .listRowBackground(paper)
                    }
                    if PremiumPreview.isOffered {
                        Section {
                            PremiumPreviewToggle()
                                .padding(.vertical, 4)
                                .listRowSeparator(.hidden)
                        }
                        .listSectionSeparator(.hidden)
                        .listRowBackground(paper)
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
                    .listSectionSeparator(.hidden)
                    .listRowBackground(paper)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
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

    /// The heading and what syncs, in place of a navigation title.
    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Settings")
                .font(.system(size: titleSize, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("settings-title")
            Text("Sign in to Bluesky and Mastodon on each device. The rest syncs through iCloud.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 8)
        .padding(.bottom, 6)
        .listRowSeparator(.hidden)
        .listRowBackground(paper)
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
    private var feedsHeader: some View {
        HStack(alignment: .center, spacing: 16) {
            SectionLabel(title: "Feeds", count: rssSources.count)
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

    // Sized for the design, and scaled with the reader's text size.
    #if os(iOS)
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize: CGFloat = 36
    #else
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize: CGFloat = 30
    #endif

    private var rule: Color { .paint(Broadsheet.rule) }
    private var paper: Color { .paint(Broadsheet.paper) }

    /// Starts what the File menu asked for, in the key window only, so
    /// other windows leave it alone.
    private func takeRequest() {
        #if os(macOS)
        guard activeState == .key else { return }
        #endif
        switch requests.pending {
        case .addFeed?: isAdding = true
        case .importOPML?: isImporting = true
        case nil: return
        }
        requests.pending = nil
    }

    /// Account sources are listed under their account instead.
    private var rssSources: [Source] { feeds.sources.filter { $0.kind == .rss } }
    private var failing: Set<String> { Set(feeds.failing.map(\.id)) }

    /// Declared in Info.plist (UTImportedTypeDeclarations), so the picker
    /// knows .opml files as XML with a proper icon.
    private static let opmlTypes: [UTType] = [UTType(importedAs: "org.opml.opml", conformingTo: .xml), .xml]
}

/// Asks for Settings to open and start an action, from the File menu.
@MainActor @Observable
final class SourcesRequests {
    var pending: SettingsScreen.Action?
    /// Windows showing the timeline, which act on `pending`. On the Mac
    /// the menu stays after the last one closes.
    var openWindows = 0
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
        requests.pending = action
        if requests.openWindows == 0 {
            openWindow(id: InfluxApp.windowID)
        }
    }
}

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
    var size: CGFloat = 8

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// A small-capitals section label, with a count when it has one.
private struct SectionLabel: View {
    let title: String
    var count: Int?

    var body: some View {
        HStack(spacing: 6) {
            Text(title.uppercased())
                .foregroundStyle(.secondary)
            if let count {
                Text("\(count)")
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.caption.weight(.semibold))
        .tracking(0.9)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// A section label as a row of its own, so its hairline is drawn and
/// placed like the rows' own: from the dots to the edge.
private struct LabelRow: ViewModifier {
    let rule: Color

    func body(content: Content) -> some View {
        content
            .padding(.top, 14)
            .padding(.bottom, 2)
            .listRowSeparator(.visible, edges: .bottom)
            .listRowSeparator(.hidden, edges: .top)
            .listRowSeparatorTint(rule)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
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
