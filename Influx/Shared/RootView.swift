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
    @FocusState private var findFocused: Bool
    @Environment(\.scenePhase) private var scenePhase
    /// When the app last went to the background, for how long it was away.
    @State private var wentAwayAt: ContinuousClock.Instant?
    #if os(macOS)
    @Environment(\.controlActiveState) private var activeState
    #endif

    init(app: AppModel, retry: @escaping () -> Void = {}) {
        self.app = app
        self.retry = retry
        let jumps = TimelineJumps()
        _jumps = State(initialValue: jumps)
        _find = State(initialValue: TimelineFind(jumps: jumps))
    }

    var body: some View {
        if let error = app.storeError {
            StoreErrorView(error: error, retry: retry)
        } else {
            // The sign-in alert pushes the timeline down rather than
            // covering its first row.
            VStack(spacing: 0) {
                SignInAlert(accounts: app.accounts, states: app.feeds.states)
                timeline
            }
            // Under the "Syncing in Progress" screen the timeline can't be
            // reached by VoiceOver either, which could scroll it.
            .accessibilityHidden(app.syncingGate?.coversTimeline == true)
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

    private var timeline: some View {
        // Leaving a view saves its place; the next one opens at its own.
        timelineScreen
            .id(app.views.selectedID)
            .ignoresSafeArea()
            .focusedSceneValue(\.timelineJumps, jumps)
            .focusedSceneValue(\.timelineItems, items)
            .focusedSceneValue(\.timelineFind, find)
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
            .overlay(alignment: .topTrailing) {
                if !find.isPresented {
                    buttons
                }
            }
            .overlay(alignment: .topLeading) {
                // Clear of the buttons on the right, on the narrowest phone.
                if !find.isPresented {
                    FailingFeedsNotice(feeds: app.feeds) { showsSources = true }
                        .frame(maxWidth: 160, alignment: .leading)
                        .padding(.leading, 16)
                }
            }
            #else
            .searchable(text: $find.query, isPresented: $find.isPresented, placement: .toolbar, prompt: "Find in Timeline")
            .searchFocused($findFocused)
            .navigationTitle(app.views.selectedName)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    ViewMenu(views: app.views) { showsViews = true }
                }
                if let sync = app.sync {
                    ToolbarItem {
                        SyncButton(sync: sync)
                    }
                }
                ToolbarItem {
                    Button("Sources", systemImage: "list.bullet") { showsSources = true }
                        .accessibilityIdentifier("sources-button")
                }
            }
            .overlay(alignment: .top) {
                FailingFeedsNotice(feeds: app.feeds) { showsSources = true }
                    .padding(.top, 8)
            }
            #endif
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
                    #if os(iOS)
                    // A backgrounded phone may have missed another device's
                    // move. A brief inactive interruption did not suspend it.
                    let away = wentAwayAt.map { ContinuousClock.now - $0 } ?? .zero
                    app.sync?.cameBack(after: away, fromBackground: wentAwayAt != nil)
                    wentAwayAt = nil
                    #endif
                    // The Mac's returns (switching back, waking, reopening
                    // the window) are watched by SyncReturns, from AppKit:
                    // a scene phase doesn't change for most of them.
                }
            }
    }

    private var timelineScreen: TimelineScreen {
        #if os(iOS)
        // Under Find's bar and its matches or veil, the timeline can't be
        // reached by VoiceOver either.
        TimelineScreen(app: app, viewID: app.views.selectedID, jumps: jumps, items: items,
                       isCovered: find.isPresented, syncHoldsScrolling: app.syncingGate?.coversTimeline == true)
        #else
        TimelineScreen(app: app, viewID: app.views.selectedID, jumps: jumps, items: items)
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
