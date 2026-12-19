import SwiftUI
import InfluxKit

/// The shell. The timeline is a UICollectionView on iOS and an
/// NSCollectionView on macOS, hosted here.
struct RootView: View {
    let app: AppModel
    /// Opens the library again, after it failed to open.
    var retry: () -> Void = {}
    @State private var showsSources = false
    @State private var showsViews = false
    @State private var jumps: TimelineJumps
    @State private var find: TimelineFind
    @State private var items = TimelineItems()
    /// The window's Desk (ADR 0059): the reading pane and the sidebar's
    /// counts, kept across view switches.
    @State private var desk: Desk
    /// Whether the Desk's sidebar shows. Set from the window's width when
    /// it crosses `DeskLayout.sidebarBesideFrom`, and by the reader.
    @State private var sidebar: NavigationSplitViewVisibility = .all
    @FocusState private var findFocused: Bool
    @Environment(\.scenePhase) private var scenePhase
    /// When the app last went to the background, for how long it was away.
    @State private var wentAwayAt: ContinuousClock.Instant?
    #if os(macOS)
    @Environment(\.controlActiveState) private var activeState
    #endif

    /// `desk` is for tests that open a page in the pane; a window makes
    /// its own.
    init(app: AppModel, desk: Desk? = nil, retry: @escaping () -> Void = {}) {
        self.app = app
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
            withLifecycle(GeometryReader { geometry in
                shell(width: geometry.size.width)
            })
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
    private func shell(width: CGFloat) -> some View {
        #if os(iOS)
        if DeskLayout.arrangement(width: width) == .phone {
            phone
        } else {
            deskShell(width: width)
        }
        #else
        deskShell(width: width)
        #endif
    }

    /// The iPhone's layout: the timeline across the window, the Reader in a
    /// sheet.
    private var phone: some View {
        // The sign-in alert pushes the timeline down rather than
        // covering its first row.
        VStack(spacing: 0) {
            SignInAlert(accounts: app.accounts, states: app.feeds.states)
            timeline(.phone)
        }
        // Under the "Syncing in Progress" screen the timeline can't be
        // reached by VoiceOver either, which could scroll it.
        .accessibilityHidden(app.syncingGate?.coversTimeline == true)
        .onAppear {
            desk.arrangement = .phone
            desk.stop()
        }
    }

    /// The Desk: the sidebar, then the timeline, the spine and the reading
    /// pane.
    private func deskShell(width: CGFloat) -> some View {
        NavigationSplitView(columnVisibility: $sidebar) {
            DeskSidebar(app: app, desk: desk, showSources: { showsSources = true }, editViews: { showsViews = true })
                .navigationSplitViewColumnWidth(min: 200, ideal: DeskLayout.sidebarWidth - 20, max: 320)
        } detail: {
            VStack(spacing: 0) {
                SignInAlert(accounts: app.accounts, states: app.feeds.states)
                DeskColumns(desk: desk, viewName: app.views.selectedName) { arrangement in
                    deskTimeline(arrangement)
                }
            }
            .background(Color.paint(Broadsheet.paper))
            .accessibilityHidden(app.syncingGate?.coversTimeline == true)
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #else
            .navigationTitle(app.views.selectedName)
            // The window's own title would take the title of the page in
            // the pane, whose stack reaches the window's toolbar. The view's
            // name and its count go in an item of their own instead.
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(app.views.selectedName)
                            .font(.headline)
                        Text(aheadLine)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("desk-title")
                }
                .sharedBackgroundVisibility(.hidden)
                // Find stays at the trailing end, where the title kept it.
                ToolbarSpacer(.flexible)
            }
            #endif
        }
        #if os(macOS)
        .searchable(text: $find.query, isPresented: $find.isPresented, placement: .toolbar, prompt: "Find in Timeline")
        .searchFocused($findFocused)
        #endif
        .onChange(of: DeskLayout.sidebarFitsBeside(windowWidth: width), initial: true) { _, fits in
            sidebar = fits ? .all : .detailOnly
        }
        .onAppear { desk.watch(viewID: app.views.selectedID) }
        .onChange(of: app.views.selectedID) { _, viewID in desk.watch(viewID: viewID) }
    }

    /// "214 ahead of your place, oldest first".
    private var aheadLine: String {
        let ahead = desk.tally.views[app.views.selectedID]
        return ahead.map { "\($0.formatted()) ahead of your place, oldest first" } ?? "Oldest first"
    }

    /// The timeline's column in the Desk: on iPad with its own header,
    /// since the window has no toolbar; on the Mac under the window's.
    @ViewBuilder
    private func deskTimeline(_ arrangement: DeskLayout.Arrangement) -> some View {
        #if os(iOS)
        VStack(spacing: 0) {
            DeskTimelineHeader(title: app.views.selectedName, subtitle: aheadLine,
                               showsSidebarButton: sidebar == .detailOnly,
                               showSidebar: { sidebar = .all }, find: { find.begin() })
                .padding(.trailing, arrangement == .desk ? DeskLayout.spineWidth : 0)
            timeline(arrangement)
        }
        #else
        timeline(arrangement)
        #endif
    }

    private func timeline(_ arrangement: DeskLayout.Arrangement) -> some View {
        // Leaving a view saves its place; the next one opens at its own.
        timelineScreen(arrangement)
            .id(app.views.selectedID)
            .ignoresSafeArea(edges: arrangement == .phone ? .all : .bottom)
            #if os(macOS)
            // Typing in Find stands a list of matches in for the timeline,
            // which stays underneath, where it was.
            .overlay {
                if find.showsResults {
                    FindResults(find: find)
                }
            }
            #endif
            .overlay(alignment: .top) {
                #if os(iOS)
                // Not under Find, which covers it: nobody could see it
                // there, but VoiceOver could still press it.
                if !find.isPresented {
                    ReturnFromResultButton(jumps: jumps)
                        .padding(.top, 52)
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
            // The iPhone's buttons; the Desk has its sidebar and header.
            .overlay(alignment: .topTrailing) {
                if arrangement == .phone, !find.isPresented {
                    buttons
                }
            }
            .overlay(alignment: arrangement == .phone ? .topLeading : .top) {
                // Clear of the buttons on the right, on the narrowest phone.
                if !find.isPresented {
                    FailingFeedsNotice(feeds: app.feeds) { showsSources = true }
                        .frame(maxWidth: arrangement == .phone ? 160 : 320, alignment: arrangement == .phone ? .leading : .center)
                        .padding(.leading, arrangement == .phone ? 16 : 0)
                        .padding(.top, arrangement == .phone ? 0 : 8)
                }
            }
            #else
            .overlay(alignment: .top) {
                FailingFeedsNotice(feeds: app.feeds) { showsSources = true }
                    .padding(.top, 8)
            }
            #endif
    }

    /// What every window does, whichever layout it shows: its links, its
    /// sheets, and starting the app's watches.
    private func withLifecycle(_ content: some View) -> some View {
        content
            .focusedSceneValue(\.timelineJumps, jumps)
            .focusedSceneValue(\.timelineItems, items)
            .focusedSceneValue(\.timelineFind, find)
            // A link back to an item, from Sammy: also the one that
            // launched the app. Everything else on the scheme is ignored.
            .onOpenURL { url in
                // The link is what the reader asked for now: a Sources or
                // Views sheet would hide the item or notice it leads to.
                if ItemLink(url, scheme: ItemLinkRoute.scheme) != nil {
                    showsSources = false
                    showsViews = false
                }
                Task { await ItemLinkRoute.open(url, store: app.store, views: app.views, items: items) }
            }
            .onChange(of: find.focusRequest) { findFocused = true }
            .onChange(of: jumps.rowsChanged) { find.rowsChanged() }
            .sheet(isPresented: $showsSources) {
                SourcesScreen(feeds: app.feeds, accounts: app.accounts, requests: app.sourcesRequests, inbox: app.sammyInbox,
                              syncService: app.syncService)
            }
            .sheet(isPresented: $showsViews) {
                ViewsScreen(views: app.views, feeds: app.feeds)
            }
            // Initial too, for a window the File menu opened to take a request.
            .onChange(of: app.sourcesRequests.pending, initial: true) { showSourcesIfAsked() }
            #if os(macOS)
            // Only the key window takes a request, so it may arrive just after.
            .onChange(of: activeState) { showSourcesIfAsked() }
            #endif
            .onAppear {
                app.sourcesRequests.openWindows += 1
                #if os(macOS)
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
                #endif
                // After the first screen, so MetricKit and StoreKit don't
                // load during launch.
                app.startFieldPerformance()
                // After the first screen, so CloudKit's frameworks don't
                // load during launch.
                await app.sync?.start()
            }
            // Bookmarks made on another device or in another app show up
            // when the view opens, not at the next pass. A search was of
            // the view left behind, so it closes.
            .onChange(of: app.views.selectedID) { _, viewID in
                find.cancel()
                if viewID == SavedView.bookmarksID {
                    Task { await app.accounts.refresh() }
                }
            }
            #if os(iOS)
            .onChange(of: scenePhase, initial: true) { _, phase in
                app.setOnScreen(phase == .active)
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

    private func timelineScreen(_ arrangement: DeskLayout.Arrangement) -> TimelineScreen {
        // The spine shows only beside the pane; the open row's wash
        // wherever the pane does.
        let spine = arrangement == .desk
        let openRow = arrangement == .phone ? nil : desk.openRowKey
        #if os(iOS)
        // Under Find's bar and its matches or veil, or the folded pane slid
        // out over it, the timeline can't be reached by VoiceOver either.
        let covered = find.isPresented || (arrangement == .folded && desk.slidOver)
        return TimelineScreen(app: app, viewID: app.views.selectedID, jumps: jumps, items: items,
                              isCovered: covered, syncHoldsScrolling: app.syncingGate?.coversTimeline == true,
                              desk: desk, showsSpine: spine, openRowKey: openRow)
        #else
        return TimelineScreen(app: app, viewID: app.views.selectedID, jumps: jumps, items: items,
                              desk: desk, showsSpine: spine, openRowKey: openRow)
        #endif
    }

    #if os(iOS)
    /// The sync, view, find and sources buttons at the top right.
    private var buttons: some View {
        HStack(spacing: 8) {
            if let sync = app.sync {
                SyncButton(sync: sync)
                    .buttonStyle(.glass)
            }
            ViewMenu(views: app.views) { showsViews = true }
                .buttonStyle(.glass)
            Button("Find in Timeline", systemImage: "magnifyingglass") { find.begin() }
                .accessibilityIdentifier("find-button")
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
            Button("Sources", systemImage: "list.bullet") { showsSources = true }
                .accessibilityIdentifier("sources-button")
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
        }
        .padding(.trailing, 16)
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
    /// Opens Sources for a File menu request, in the key window only.
    private func showSourcesIfAsked() {
        guard app.sourcesRequests.pending != nil else { return }
        #if os(macOS)
        guard activeState == .key else { return }
        #endif
        showsSources = true
    }
}

/// Shown instead of the timeline when the library file can't be opened.
private struct StoreErrorView: View {
    let error: any Error
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Influx can't open its library", systemImage: "exclamationmark.triangle")
        } description: {
            Text("Nothing can be saved until it opens. If this keeps happening, check that your disk has free space.\n\n\(error.localizedDescription)")
        } actions: {
            Button("Try Again", action: retry)
                .accessibilityIdentifier("store-retry")
        }
        .accessibilityIdentifier("store-error")
    }
}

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
