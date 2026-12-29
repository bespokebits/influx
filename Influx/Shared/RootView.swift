import SwiftUI
import InfluxKit

/// The shell. The timeline is a UICollectionView on iOS and an
/// NSCollectionView on macOS, hosted here.
struct RootView: View {
    let app: AppModel
    /// Opens the library again, after it failed to open.
    var retry: () -> Void = {}
    @State private var menus: FlatMenus
    @State private var showsSettings = false
    @State private var feedActions = FeedActions()
    /// A view's editor, a new view, or adding an account or a feed, from
    /// the sidebar's Add menu or the iPhone's view menu.
    @State private var library: LibrarySheet?
    @State private var jumps: TimelineJumps
    @State private var find: TimelineFind
    @State private var items = TimelineItems()
    /// The window's Desk (ADR 0059): the reading pane and the sidebar's
    /// counts, kept across view switches.
    @State private var desk: Desk
    /// Showing the reader must never change the user's sidebar choice.
    @State private var sidebar: NavigationSplitViewVisibility
    #if os(iOS)
    @FocusState private var findFocused: Bool
    #endif
    @Environment(\.scenePhase) private var scenePhase
    /// When the app last went to the background, for how long it was away.
    @State private var wentAwayAt: ContinuousClock.Instant?
    #if os(macOS)
    @State private var windowTimeline = WindowTimeline()
    /// The width under the window's toolbar, which Find's field fits.
    @State private var detailWidth: CGFloat = 800
    @Environment(\.controlActiveState) private var activeState
    #endif

    /// `desk` is for tests that open a page in the pane; a window makes
    /// its own.
    init(app: AppModel, desk: Desk? = nil, sidebar: NavigationSplitViewVisibility = .detailOnly,
         menus: FlatMenus = FlatMenus(), retry: @escaping () -> Void = {}) {
        self.app = app
        _sidebar = State(initialValue: sidebar)
        _menus = State(initialValue: menus)
        self.retry = retry
        let jumps = TimelineJumps()
        _jumps = State(initialValue: jumps)
        _find = State(initialValue: TimelineFind(jumps: jumps))
        _desk = State(initialValue: desk ?? Desk(app: app))
    }

    var body: some View {
        if let error = app.storeError {
            StoreErrorView(error: error, retry: retry)
        } else {
            withLifecycle(shell.flatMenuHost(menus))
            .modifier(FeedDialogs(feeds: app.feeds, actions: feedActions))
            .onChange(of: SignInWatch(accounts: app.accounts.accounts, states: app.feeds.states), initial: true) { _, watch in
                SignInNotices.update(accounts: watch.accounts, states: watch.states)
            }
            // Until the place from other devices is in, the timeline can't
            // be scrolled from a stale one.
            .overlay {
                if let gate = app.syncingGate {
                    SyncingOverlay(gate: gate)
                }
            }
        }
    }

    /// The iPhone layout in a narrow window, the Desk in a wide one
    /// (ADR 0059). The Mac window is never narrower than the Desk.
    @ViewBuilder
    private var shell: some View {
        #if os(iOS)
        GeometryReader { geometry in
            if DeskLayout.arrangement(width: geometry.size.width) == .phone {
                phone
            } else {
                deskShell
            }
        }
        #else
        deskShell
        #endif
    }

    /// The iPhone's layout: the timeline across the window, the Reader in a
    /// sheet.
    private var phone: some View {
        // The sign-in alert pushes the timeline down rather than
        // covering its first row.
        VStack(spacing: 0) {
            SignInAlert(accounts: app.accounts, states: app.feeds.states)
            #if os(iOS)
            if !find.isPresented {
                phoneStrip
            }
            #endif
            timeline(.phone)
        }
        // Under the "Syncing in Progress" screen the timeline can't be
        // reached by VoiceOver either, which could scroll it.
        .accessibilityHidden(app.syncingGate?.coversTimeline == true)
        .onAppear {
            desk.arrangement = .phone
            desk.watch()
        }
    }

    /// The Desk: the sidebar, then the timeline, the spine and the reading
    /// pane.
    private var deskShell: some View {
        NavigationSplitView(columnVisibility: $sidebar) {
            DeskSidebar(app: app, desk: desk, open: { library = $0 }, showSettings: { showsSettings = true })
                .navigationSplitViewColumnWidth(min: 200, ideal: DeskLayout.sidebarWidth - 20, max: 320)
                #if os(macOS)
                .toolbar(removing: .sidebarToggle)
                #endif
        } detail: {
            VStack(spacing: 0) {
                SignInAlert(accounts: app.accounts, states: app.feeds.states)
                DeskColumns(desk: desk) { arrangement, postWidth in
                    deskTimeline(arrangement, postWidth: postWidth)
                }
            }
            .background(Color.paint(Broadsheet.paper))
            .accessibilityHidden(app.syncingGate?.coversTimeline == true)
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #else
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { detailWidth = $0 }
            .navigationTitle(app.views.selectedName)
            // The window's own title would take the title of the page in
            // the pane, whose stack reaches the window's toolbar. The view's
            // name goes in an item of their own instead.
            .toolbar(removing: .title)
            .toolbar {
                // The system's own sidebar button and search field keep their
                // glass whatever is asked of them, so both are the app's.
                ToolbarItem(placement: .navigation) {
                    Button("Toggle Sidebar", systemImage: "sidebar.leading") {
                        withAnimation { sidebar = sidebar == .detailOnly ? .all : .detailOnly }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(FlatButtonStyle())
                    .font(.system(size: 15))
                    .help("Show or hide the sidebar")
                    .accessibilityIdentifier("toggle-sidebar")
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .navigation) {
                    AtMost(width: nameWidth) {
                        Text(app.views.selectedName)
                            .font(.headline)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("desk-title")
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .navigation) { selectedFeedMenu }
                .sharedBackgroundVisibility(.hidden)
                // Find stays at the trailing end, where the title kept it.
                ToolbarSpacer(.flexible)
                ToolbarItem {
                    if let sync = app.sync { SyncButton(sync: sync).buttonStyle(.plain) }
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem {
                    FindField(find: find)
                        .frame(width: findWidth)
                }
                .sharedBackgroundVisibility(.hidden)
            }
            #endif
        }
        .onAppear { desk.watch() }
    }

    #if os(macOS)
    /// Find and the view's name share the bar, and neither may be pushed
    /// into the system's overflow button: a long name is cut short first.
    private var findWidth: CGFloat { min(260, max(140, detailWidth - 330)) }
    private var nameWidth: CGFloat {
        // The window's buttons sit in the same bar while the sidebar is shut.
        let controls: CGFloat = sidebar == .detailOnly ? 180 : 100
        return max(60, detailWidth - controls - findWidth - (app.sync == nil ? 0 : 44) - (selectedFeed == nil ? 0 : 44))
    }
    #endif

    private var selectedFeed: Source? {
        switch SavedView.Scope(viewID: app.views.selectedID) {
        case .source(let id): return app.feeds.sources.first { $0.id == id && $0.kind == .rss }
        case .service(.rss):
            let rss = app.feeds.sources.filter { $0.kind == .rss }
            return rss.count == 1 ? rss.first : nil
        default: return nil
        }
    }

    @ViewBuilder private var selectedFeedMenu: some View {
        if let source = selectedFeed {
            FeedMenu(source: source, actions: feedActions, showPicture: true)
                .flatContextMenu(feedActions.items(for: source))
        }
    }

    /// The timeline's column in the Desk: on iPad with its own header,
    /// since the window has no toolbar; on the Mac under the window's.
    @ViewBuilder
    private func deskTimeline(_ arrangement: DeskLayout.Arrangement, postWidth: Double?) -> some View {
        #if os(iOS)
        VStack(spacing: 0) {
            DeskTimelineHeader(title: app.views.selectedName, sync: app.sync, feed: selectedFeed, actions: feedActions,
                               showsSidebarButton: sidebar == .detailOnly,
                               showSidebar: { sidebar = .all }, find: { find.begin() })
            timeline(arrangement, postWidth: postWidth)
        }
        #else
        timeline(arrangement)
        #endif
    }

    private func timeline(_ arrangement: DeskLayout.Arrangement, postWidth: Double? = nil) -> some View {
        // Picking even the same source again starts a fresh visit.
        timelineScreen(arrangement, postWidth: postWidth)
            .menuOrigin(menus.active?.timelinePoint == nil ? nil : menus.active?.id, menus: menus)
            .id(app.views.selectedID)
            .id(app.views.sourceVisit)
            .ignoresSafeArea(edges: .bottom)
            .accessibilityHidden(isFirstRun)
            // Nothing to read yet: what Influx is, and what to add.
            .overlay {
                if isFirstRun {
                    FirstRunScreen(open: { library = $0 }, importOPML: { app.sourcesRequests.pending = .importOPML })
                }
            }
            #if os(macOS)
            // Typing in Find stands a list of matches in for the timeline,
            // which stays underneath, where it was.
            .overlay {
                if find.showsResults {
                    ScrollViewReader { reader in
                        FindResults(find: find)
                            .onChange(of: find.selectedResult?.id) { _, id in
                                if let id { reader.scrollTo(id, anchor: .center) }
                            }
                    }
                    .overlay(alignment: .top) {
                        TimelineTopEdgeView()
                            .frame(height: TimelineTopEdge.height)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
            #endif
            .overlay(alignment: .top) {
                #if os(iOS)
                // Not under Find, which covers it: nobody could see it
                // there, but VoiceOver could still press it.
                if !find.isPresented {
                    ReturnFromResultButton(jumps: jumps)
                        .padding(.top, 8)
                }
                #else
                ReturnFromResultButton(jumps: jumps)
                    .padding(.top, 8)
                #endif
            }
            .animation(.default, value: jumps.offersReturn)
            #if os(iOS)
            // Find covers the timeline, which stays underneath, where it
            // was: the field on a band of paper, then the matches. Until
            // something is typed the timeline shows through a veil of
            // paper, and a tap on it closes Find.
            .overlay {
                if find.isPresented {
                    VStack(spacing: 0) {
                        findBar
                        if find.showsResults {
                            FindResults(find: find)
                                .background(Color.paint(Broadsheet.paper).ignoresSafeArea(edges: .bottom))
                        } else {
                            Color.paint(Broadsheet.paper)
                                .opacity(0.72)
                                .ignoresSafeArea(edges: .bottom)
                                .contentShape(Rectangle())
                                .onTapGesture { find.cancel() }
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
            .overlay(alignment: .top) {
                if !find.isPresented {
                    FailingFeedsNotice(feeds: app.feeds) { app.sourcesRequests.pending = .feeds }
                        .frame(maxWidth: 320)
                        .padding(.top, 8)
                }
            }
            #else
            .overlay(alignment: .top) {
                FailingFeedsNotice(feeds: app.feeds) { app.sourcesRequests.pending = .feeds }
                    .padding(.top, 8)
            }
            #endif
    }

    /// Whether nothing is followed yet, once the list has been read.
    private var isFirstRun: Bool {
        app.feeds.hasLoadedSources && app.feeds.sources.isEmpty && app.accounts.accounts.isEmpty
    }

    /// What every window does, whichever layout it shows: its links, its
    /// sheets, and starting the app's watches.
    private func withLifecycle(_ content: some View) -> some View {
        content
            .focusedSceneValue(\.timelineJumps, menus.active == nil ? jumps : nil)
            .focusedSceneValue(\.timelineItems, menus.active == nil ? items : nil)
            .focusedSceneValue(\.timelineFind, menus.active == nil ? find : nil)
            // A link back to an item, from Sammy: also the one that
            // launched the app. Everything else on the scheme is ignored.
            .onOpenURL { url in
                // The link is what the reader asked for now: Settings or a
                // view's editor would hide the item or notice it leads to.
                if ItemLink(url, scheme: ItemLinkRoute.scheme) != nil {
                    menus.close()
                    showsSettings = false
                    library = nil
                }
                Task { await ItemLinkRoute.open(url, store: app.store, views: app.views, items: items) }
            }
            #if os(iOS)
            .onChange(of: find.focusRequest) { findFocused = true }
            #endif
            .onChange(of: jumps.rowsChanged) { find.rowsChanged() }
            .sheet(isPresented: $showsSettings) {
                SettingsScreen(feeds: app.feeds, accounts: app.accounts, requests: app.sourcesRequests, inbox: app.sammyInbox,
                               syncService: app.syncService)
            }
            .sheet(item: $library) { sheet in
                switch sheet {
                case .sources: SourceList(views: app.views, feeds: app.feeds)
                case .newView: NewViewSheet(views: app.views, feeds: app.feeds)
                case let .editView(viewID): ViewEditorSheet(views: app.views, feeds: app.feeds, viewID: viewID)
                case .chooseAccount: AccountChooser(accounts: app.accounts)
                case .addFeed: AddFeedSheet(feeds: app.feeds)
                case .addAccount(.mastodon): AddMastodonSheet(accounts: app.accounts)
                case .addAccount(.bluesky): AddBlueskySheet(accounts: app.accounts)
                case .addAccount(.sammy): AddSammySheet(accounts: app.accounts)
                }
            }
            // A service's or a source's timeline is named by its sources,
            // and goes back to All once its sources are gone, the last one
            // included. Before the list is read, nothing is gone.
            .onChange(of: app.feeds.sources, initial: true) { _, sources in
                let rss = sources.filter { $0.kind == .rss }
                app.views.singleFeedTitle = rss.count == 1 ? rss.first?.choices.title : nil
                app.views.sourceTitles = Dictionary(sources.map { ($0.id, $0.displayTitle) }, uniquingKeysWith: { first, _ in first })
            }
            .onChange(of: app.feeds.hasLoadedSources ? app.feeds.sources : nil, initial: true) { _, sources in
                if let sources { app.views.dropMissingSlice(sources: sources) }
            }
            // Initial too, for a window a menu opened to take a request.
            .onChange(of: app.sourcesRequests.pending, initial: true) { showSourcesIfAsked() }
            #if os(macOS)
            // Only the key window takes a request, so it may arrive just after.
            .onChange(of: activeState) {
                if activeState == .key { app.sourcesRequests.desk = desk }
                showSourcesIfAsked()
            }
            // Asked for while another sheet was in front: once it closes.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification).receive(on: DispatchQueue.main)) { _ in
                showSourcesIfAsked()
            }
            #endif
            .onAppear {
                app.sourcesRequests.openWindows += 1
                #if os(macOS)
                app.sourcesRequests.desk = desk
                app.syncReturns?.windowOpened()
                #endif
            }
            .onDisappear { app.sourcesRequests.openWindows -= 1 }
            .task {
                app.views.start()
                app.feeds.start()
                app.accounts.start()
                app.sammyInbox.start()
                // The server serves the feeds again (a purchase it took):
                // read them now.
                app.syncService?.servedAgain = { [app] in Task { await app.feeds.refresh() } }
                app.syncService?.start()
                // Sources synced from another device are fetched right away.
                app.sync?.onSourcesChanged = { [app] in
                    Task { await app.feeds.refresh() }
                    Task { await app.accounts.refresh() }
                }
                #if os(macOS)
                app.syncReturns?.start()
                app.screenPresence.start()
                // After the first screen too, so Sparkle doesn't load during
                // launch.
                Updates.start()
                #endif
                // After the first screen, so MetricKit and StoreKit don't
                // load during launch.
                app.startFieldPerformance()
                // After the first screen, so CloudKit's frameworks don't
                // load during launch.
                await app.sync?.start()
            }
            // Choosing the same source again starts a new timeline without changing its ID.
            .onChange(of: app.views.sourceVisit) { find.cancel() }
            // Bookmarks made on another device or in another app show up
            // when the view opens, not at the next pass. A search was of
            // the view left behind, so it closes.
            .onChange(of: app.views.selectedID) { _, viewID in
                find.cancel()
                if viewID == SavedView.bookmarksID {
                    Task { await app.accounts.refreshBookmarks() }
                }
            }
            #if os(iOS)
            .onChange(of: scenePhase, initial: true) { _, phase in
                if let onScreen = phase.isOnScreen { app.setOnScreen(onScreen) }
                // The first phase may already be active, or the app may
                // have launched in the background without a phase change.
                if phase == .active {
                    let away = wentAwayAt.map { ContinuousClock.now - $0 } ?? .zero
                    app.sync?.cameBack(after: away, fromBackground: wentAwayAt != nil)
                    wentAwayAt = nil
                }
            }
            #endif
            .onChange(of: scenePhase) { _, phase in
                TimelineController.translationActivity(phase == .active, store: app.store)
                if phase == .background {
                    wentAwayAt = .now
                    #if os(iOS)
                    // The Mac's leavings are watched by SyncReturns. The
                    // diagnostics go within the same background grant.
                    app.sync?.gate.prepareForReturn()
                    app.putAwayInBackground()
                    #else
                    // What this visit logged, while it is fresh.
                    DiagnosticsSharing.shared.send()
                    #endif
                }
                if phase == .active {
                    // Coming on screen fetches what is older than its
                    // on-screen interval (`AppModel.setOnScreen`), not
                    // every source again.
                    app.sammyInbox.send()
                    // Paired on another device while this one was running.
                    DiagnosticsSharing.shared.checkPairing()
                    // The Mac's returns (switching back, waking, reopening
                    // the window) are watched by SyncReturns, from AppKit:
                    // a scene phase doesn't change for most of them.
                }
            }
    }

    private func timelineScreen(_ arrangement: DeskLayout.Arrangement, postWidth: Double?) -> TimelineScreen {
        // The spine shows only beside the pane; the open row's wash
        // wherever the pane does.
        let spine = arrangement == .desk && desk.open != nil
        let openRow = arrangement == .phone ? nil : desk.openRowKey
        let unread = desk.tally.visibleUnread(for: app.views.selectedID) ?? 0
        #if os(iOS)
        // Under Find's bar and its matches or veil, or the folded pane slid
        // out over it, the timeline can't be reached by VoiceOver either.
        let covered = menus.active != nil || find.isPresented || (arrangement == .folded && desk.open != nil)
        return TimelineScreen(app: app, viewID: app.views.selectedID, jumps: jumps, items: items, menus: menus, viewUnread: unread,
                              isCovered: covered, syncHoldsScrolling: app.syncingGate?.coversTimeline == true,
                              desk: desk, showsSpine: spine, openRowKey: openRow,
                              postWidth: postWidth, holdsRows: desk.dividerMoves)
        #else
        return TimelineScreen(app: app, viewID: app.views.selectedID, jumps: jumps, items: items, menus: menus, viewUnread: unread,
                              windowTimeline: windowTimeline, sourceVisit: app.views.sourceVisit,
                              desk: desk, showsSpine: spine, openRowKey: openRow, holdsRows: desk.dividerMoves)
        #endif
    }

    #if os(iOS)
    /// The iPhone's strip above the posts (influx-dev#518): the view shown,
    /// which opens the view menu, then sync and Find, flat on a
    /// solid sheet with a hairline under it.
    private var phoneStrip: some View {
        HStack(spacing: 2) {
            ViewMenu(views: app.views, sources: app.feeds.sources, desk: desk,
                     settings: { showsSettings = true }, open: { library = $0 })
            selectedFeedMenu
            Spacer(minLength: 8)
            if let sync = app.sync {
                SyncButton(sync: sync)
                    .buttonStyle(.plain)
                    .frame(minWidth: 44, minHeight: 44)
            }
            Button("Find in Timeline", systemImage: "magnifyingglass") { find.begin() }
                .accessibilityIdentifier("find-button")
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .font(.system(size: 17, weight: .medium))
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .tint(Color.paint(Broadsheet.ink))
        .padding(.leading, 18)
        .padding(.trailing, 8)
        .frame(height: 54)
        .background(Color.paint(Broadsheet.paper).ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.paint(Broadsheet.rule)).frame(height: 1)
        }
    }

    /// The search field that comes down over the top of the timeline, on a
    /// band of paper with a hairline under it. Glass over the rows left
    /// the field's words and Cancel lying on the timeline's own text.
    private var findBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
                    .accessibilityHidden(true)
                TextField("Find in Timeline", text: $find.query,
                          prompt: Text("Find in Timeline").foregroundStyle(Color.paint(Broadsheet.ink2)))
                    .focused($findFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("find-field")
                    .onAppear { findFocused = true }
                    // The Search key puts the keyboard away and leaves the
                    // matches up.
                    .onSubmit { findFocused = false }
                    .onKeyPress(.escape) {
                        find.cancel()
                        return .handled
                    }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Capsule().fill(Color.paint(Broadsheet.wash)))
            .overlay(Capsule().strokeBorder(Color.paint(Broadsheet.rule)))
            Button("Cancel") { find.cancel() }
                .font(.body.weight(.medium))
                .accessibilityIdentifier("find-cancel")
        }
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .tint(Color.paint(Broadsheet.ink))
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(Color.paint(Broadsheet.paper).ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.paint(Broadsheet.rule))
                .frame(height: 1)
        }
        .transition(.move(edge: .top).combined(with: .opacity))
    }
    #endif
}

extension RootView {
    /// Opens Settings for a menu's request, in the key window only.
    private func showSourcesIfAsked() {
        guard let action = app.sourcesRequests.pending else { return }
        #if os(macOS)
        // One sheet at a time: with Settings up already, it takes the
        // request itself.
        guard activeState == .key, desk.window?.attachedSheet == nil else { return }
        #endif
        menus.close()
        showsSettings = true
        // Anything more than showing is left for Settings to start.
        if action == .show { app.sourcesRequests.pending = nil }
    }
}

/// Shown instead of the timeline when the library file can't be opened.
private struct StoreErrorView: View {
    let error: any Error
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Influx can’t open your timeline", systemImage: "exclamationmark.triangle")
        } description: {
            Text("Check that your disk has free space, then try again.\n\n\(error.localizedDescription)")
        } actions: {
            Button("Try Again", action: retry)
                .buttonStyle(PillButtonStyle())
                .accessibilityIdentifier("store-retry")
        }
        .accessibilityIdentifier("store-error")
    }
}

#if os(iOS)
extension ScenePhase {
    /// Whether the reader can see the app in this phase, for how often its
    /// sources are fetched (ADR 0036). Nil for an inactive scene, which
    /// changes nothing: Control Centre, a notification or the app switcher
    /// is in front of an app the reader has not left, and one starting up
    /// hasn't been shown yet.
    var isOnScreen: Bool? {
        switch self {
        case .active: true
        case .background: false
        default: nil
        }
    }
}
#endif

/// What the sign-in notices follow: the accounts, and whether each needs
/// signing in again, not every fetch's state change.
private struct SignInWatch: Equatable {
    let accounts: [Accounts.Account]
    let states: [String: SourceFetchState]

    static func == (a: Self, b: Self) -> Bool {
        a.accounts == b.accounts && a.needing == b.needing && a.states.isEmpty == b.states.isEmpty
    }

    private var needing: [String] { accounts.filter { $0.needsSignIn(states) }.map(\.id) }
}

#if os(macOS)
/// Takes its content's own width, up to `width`.
private struct AtMost: Layout {
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(width: width, height: nil)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: width, height: nil))
    }
}
#endif
