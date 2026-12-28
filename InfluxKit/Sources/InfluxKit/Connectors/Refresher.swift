import Foundation

/// The one path from a connector into the store: fetch a page, keep what is
/// inside the retention window, and store it with the source's new cursors,
/// or record the failure as the source's quiet state.
public struct Refresher: Sendable {
    public enum Outcome: Sendable, Hashable {
        /// The page was stored; `newItems` of it weren't stored before.
        case fetched(newItems: Int)
        /// `maxNewerPages` pages were stored, or as many as `catchUpLimit`
        /// allowed, and the service has more after them: the next refresh
        /// goes on from there. A stream must not take
        /// over from here, since it would move the cursor past the rest.
        case partly(newItems: Int)
        /// The source asked us to wait (a rate limit), so nothing was sent.
        case waiting(until: Date)
        /// There is nothing older to fetch.
        case reachedOldest
        /// The fetch failed; the source now shows `error` as its problem.
        case failed(ConnectorError)
        /// The task was cancelled before the page was stored, or the
        /// connector put the fetch off (`FetchPutOff`); nothing was
        /// recorded.
        case cancelled
        /// Another refresh of the source was already running, so this one
        /// did nothing.
        case alreadyRefreshing
    }

    public let store: InfluxStore

    public init(store: InfluxStore) {
        self.store = store
    }

    /// The most pages one `.newer` refresh reads while the service says it
    /// has more (`FetchedPage.hasNewer`). Mastodon, the only one that does,
    /// keeps 800 posts of a timeline: 20 pages.
    static let maxNewerPages = 20
    /// How long `refreshAll` lets one source go on asking for the next
    /// page: whatever waits for the others with it, such as the account's
    /// bookmarks, waits no longer. `RefreshSchedule` has it go on at
    /// once after them.
    public static let catchUpLimit: Duration = .seconds(5)

    /// Fetches one page of `source` with `connector` and stores it, and when
    /// catching up the pages after it until the service has no more. Each
    /// page is stored as it comes, so what was read is kept when a later
    /// one fails or the reader leaves. Throws
    /// only when the store itself fails; connector failures come back as
    /// `.failed` and are recorded on the source. One source is refreshed
    /// once at a time per store: a refresh that overlaps another of the
    /// same source returns `.alreadyRefreshing`.
    /// No page after the first is asked for once `catchUpLimit` has passed.
    public func refresh(_ source: Source, with connector: any Connector, direction: FetchDirection = .newer, now: Date = Date(),
                        catchUpLimit: Duration? = nil) async throws -> Outcome {
        let started = Date()
        let outcome = try await refreshUnlogged(source, with: connector, direction: direction, now: now, catchUpLimit: catchUpLimit)
        // On this device's clock, whatever `now` the caller dated the page by.
        await store.noteRefresh(RefreshEvent(outcome, sourceID: source.id, direction: direction == .newer ? .newer : .older,
                                             startedAt: started, at: Date()))
        return outcome
    }

    private func refreshUnlogged(_ source: Source, with connector: any Connector, direction: FetchDirection, now: Date,
                                 catchUpLimit: Duration?) async throws -> Outcome {
        guard store.beginRefresh(of: source.id) else { return .alreadyRefreshing }
        defer { store.endRefresh(of: source.id) }
        do {
            var newItems = 0
            let started = ContinuousClock.now
            for _ in 0..<Self.maxNewerPages {
                let (outcome, hasNewer) = try await refreshOnce(source, with: connector, direction: direction, now: now)
                guard case .fetched(let more) = outcome else { return outcome }
                newItems += more
                guard hasNewer, direction == .newer else { return .fetched(newItems: newItems) }
                if let catchUpLimit, ContinuousClock.now - started >= catchUpLimit { break }
            }
            return .partly(newItems: newItems)
        } catch is CancellationError {
            // The store gives up on a cancelled task's reads and writes too.
            return .cancelled
        }
    }

    /// One page, and whether the service may hold more straight after it.
    private func refreshOnce(_ source: Source, with connector: any Connector, direction: FetchDirection, now: Date) async throws -> (outcome: Outcome, hasNewer: Bool) {
        if Task.isCancelled {
            return (.cancelled, false)
        }
        let state = try await store.fetchState(sourceID: source.id) ?? SourceFetchState(sourceID: source.id)
        if let until = state.retryAfter, until > now {
            return (.waiting(until: until), false)
        }
        let cursor: Cursor?
        switch direction {
        case .newer:
            cursor = state.newerCursor
        case .older:
            guard let older = state.olderCursor, !state.reachedOldest else { return (.reachedOldest, false) }
            cursor = older
        }
        var request = Self.request(for: source, direction: direction, cursor: cursor, now: now)
        request.storedRemoteIDs = try await store.remoteIDs(sourceID: source.id)
        request.newestStored = try await store.newestItemDate(sourceID: source.id)

        let page: FetchedPage
        do {
            page = try await connector.fetch(request, from: source)
        } catch is CancellationError {
            return (.cancelled, false)
        } catch is FetchPutOff {
            // Nothing is wrong with the source and nothing was asked of
            // it, so it shows no problem and doesn't back off.
            return (.cancelled, false)
        } catch {
            if Task.isCancelled {
                return (.cancelled, false)
            }
            let failure = error as? ConnectorError ?? .badResponse(String(describing: error))
            try await store.recordFailure(failure, sourceID: source.id, at: now)
            return (.failed(failure), false)
        }

        // A page that arrives after cancellation is dropped too, so a
        // cancelled refresh never moves the cursors.
        if Task.isCancelled {
            return (.cancelled, false)
        }
        let kept = Self.inWindow(page, for: source, request: request)
        // An unchanged answer (a 304, or a page with nothing in it) writes
        // nothing, so nothing observing the store wakes for it: a source
        // fetched every 30 seconds would otherwise redraw that often.
        if Self.isUnchanged(kept, state: state, direction: direction, now: now) {
            return (.fetched(newItems: 0), page.hasNewer)
        }
        return (.fetched(newItems: try await store.record(kept, for: request, sourceID: source.id)), page.hasNewer)
    }

    /// Whether storing `page` would change nothing but the state's times,
    /// and those were recorded recently enough
    /// (`SourceFetchState.needsRecording`).
    static func isUnchanged(_ page: FetchedPage, state: SourceFetchState, direction: FetchDirection, now: Date, isStream: Bool = false) -> Bool {
        guard page.items.isEmpty, page.movedTo == nil, page.articleIcon == nil, page.feedTitle == nil else { return false }
        return !state.needsRecording(state.recording(page, direction: direction, at: now, isStream: isStream), at: now)
    }

    /// Fetches `sources` a few at a time and returns each one's outcome by
    /// source ID. One source failing doesn't stop the others.
    public func refreshAll(_ sources: [Source], with connector: any Connector, direction: FetchDirection = .newer, maxConcurrent: Int = 6, now: Date = Date()) async throws -> [String: Outcome] {
        try await withThrowingTaskGroup(of: (String, Outcome).self) { group in
            var outcomes: [String: Outcome] = [:]
            var pending = sources[...]
            func startNext() {
                guard let source = pending.popFirst() else { return }
                group.addTask { (source.id, try await refresh(source, with: connector, direction: direction, now: now, catchUpLimit: Self.catchUpLimit)) }
            }
            for _ in 0..<max(1, maxConcurrent) {
                startNext()
            }
            while let (id, outcome) = try await group.next() {
                outcomes[id] = outcome
                startNext()
            }
            return outcomes
        }
    }

    /// Pages `source` back until it holds an item from at or before `date`
    /// (the reader's place), it has nothing older, or `maxPages` pages have
    /// come. A device that started fetching recently has only the newest
    /// page; without this, the rows after the reader's place differ from
    /// another device's, and so do the unread counts. Returns how many
    /// pages were fetched.
    @discardableResult
    public func fillGap(of source: Source, with connector: any Connector, backTo date: Date, maxPages: Int = 10, now: Date = Date()) async throws -> Int {
        let notBefore = now.addingTimeInterval(-Self.retention(for: source))
        let target = max(date, notBefore)
        var pages = 0
        var seenCursors: Set<Cursor> = []
        while pages < maxPages, !Task.isCancelled {
            let oldest = try await store.oldestItemDate(sourceID: source.id, notBefore: notBefore)
            if let oldest, oldest <= target { break }
            let beforeState = try await store.fetchState(sourceID: source.id)
            if oldest == nil, beforeState?.olderCursor == nil { break }
            if let cursor = beforeState?.olderCursor {
                seenCursors.insert(cursor)
            }
            guard case .fetched = try await refresh(source, with: connector, direction: .older, now: now) else { break }
            pages += 1
            // Stop when the service has nothing older or returns a cursor we
            // have already requested. A page whose items were all filtered or
            // share `oldest` still makes progress while its older cursor moves.
            guard let afterState = try await store.fetchState(sourceID: source.id),
                  let nextCursor = afterState.olderCursor,
                  !seenCursors.contains(nextCursor) else { break }
        }
        return pages
    }

    /// Fetches the account's bookmark list with `connector` and stores it
    /// under `home`, the account's home source. Bookmarks are kept
    /// whatever their age, so nothing is dropped for the retention window.
    /// Returns how many items were new, or nil when the fetch failed, was
    /// cancelled or had to wait. It waits while the home source is asked
    /// to (a rate limit is the account's), and a rate limit it meets is
    /// recorded on the home source so the timeline waits too; any other
    /// failure stays quiet, since the timeline's own refresh shows the
    /// account's problems.
    @discardableResult
    public func refreshBookmarks(of home: Source, with connector: any Connector, now: Date = Date()) async throws -> Int? {
        if let until = try await store.fetchState(sourceID: home.id)?.retryAfter, until > now {
            return nil
        }
        let stored = try await store.remoteIDs(sourceID: home.id)
        let list: BookmarkList
        do {
            list = try await connector.bookmarks(for: home, now: now, storedRemoteIDs: stored)
        } catch let error as ConnectorError {
            if case .rateLimited = error, !Task.isCancelled {
                try await store.recordFailure(error, sourceID: home.id, at: now)
            }
            return nil
        } catch {
            return nil
        }
        if Task.isCancelled {
            return nil
        }
        let items = list.items.map { item in
            var item = item
            item.onlyInBookmarks = true
            // The list says so, whatever the post's own state came as.
            var viewer = item.viewer ?? Item.Viewer()
            viewer.bookmarked = true
            item.viewer = viewer
            return item
        }
        return try await store.storeBookmarks(items, isComplete: list.isComplete, in: home.id, fetchedAt: now)
    }

    /// One account's part of a pass over the accounts (ADR 0036): fetches
    /// `due`, then pages each of `sources`, all the account has, back to
    /// `place` (the reader's; nil when there is none), then reads the
    /// bookmark list of `home`, its home source, if it has one. The list
    /// comes last, so a post a timeline holds isn't stored a second time.
    ///
    /// Returns the outcomes of fetching `due`, by source ID. When the home
    /// source failed, the gaps and the bookmarks wait for the next pass:
    /// they ask the same server, and one that has died would be waited for
    /// again at each. Never throws, so an account whose store writes fail
    /// (it was signed out meanwhile, say) ends its own part and no other's;
    /// it then returns no outcomes. `now` is for tests.
    public func pass(over sources: [Source], due: [Source], home: Source?, place: Date?, with connector: any Connector,
                     now: Date? = nil) async -> [String: Outcome] {
        let outcomes = (try? await refreshAll(due, with: connector, now: now ?? Date())) ?? [:]
        if let home, case .failed? = outcomes[home.id] { return outcomes }
        if let place {
            for source in sources {
                _ = try? await fillGap(of: source, with: connector, backTo: place, now: now ?? Date())
            }
        }
        if let home {
            _ = try? await refreshBookmarks(of: home, with: connector, now: now ?? Date())
        }
        return outcomes
    }

    /// Stores a page fetched for `request` outside `refresh`, such as the
    /// first page of a feed just added, and returns how many items were
    /// new. While a refresh of the source is running the page is dropped,
    /// since that refresh fetches it anyway, and so is a page whose request
    /// the source's cursor has moved past since.
    @discardableResult
    public func record(_ page: FetchedPage, for source: Source, request: FetchRequest) async throws -> Int {
        let started = Date()
        guard store.beginRefresh(of: source.id) else {
            await store.noteRefresh(RefreshEvent(.alreadyRefreshing, sourceID: source.id, direction: .page, startedAt: started, at: Date()))
            return 0
        }
        defer { store.endRefresh(of: source.id) }
        let stored = try await store.record(Self.inWindow(page, for: source, request: request), for: request, sourceID: source.id)
        await store.noteRefresh(RefreshEvent(.fetched(newItems: stored), sourceID: source.id, direction: .page, startedAt: started, at: Date()))
        return stored
    }

    /// What `recordStreamed` did.
    public enum StreamedOutcome: Sendable, Hashable {
        /// Stored; this many items were new.
        case stored(newItems: Int)
        /// A fetch of the source is under way; nothing was stored.
        case busy
        /// The source has never been fetched, so a stream can't add to it
        /// yet: its first page fixes where paging back starts.
        case notFetchedYet
    }

    /// Stores items a stream sent for `source` as a page of it, through the
    /// same path as a fetched page: the window, the merge with other copies
    /// of each post (ADR 0014), and new rows below the reader's line (ADR 0041).
    /// `advancing` gives the source's next newer cursor from its current
    /// one: the stream's newest item once its statuses are known to follow
    /// on from the cursor, otherwise the same cursor. Like a fetch, it never
    /// overlaps a fetch of the same source.
    public func recordStreamed(_ items: [Item], for source: Source, now: Date = Date(),
                               advancing: @Sendable (Cursor?) -> Cursor?) async throws -> StreamedOutcome {
        let started = Date()
        let outcome = try await recordStreamedUnlogged(items, for: source, now: now, advancing: advancing)
        await store.noteRefresh(RefreshEvent(outcome, sourceID: source.id, startedAt: started, at: Date()))
        return outcome
    }

    private func recordStreamedUnlogged(_ items: [Item], for source: Source, now: Date,
                                        advancing: @Sendable (Cursor?) -> Cursor?) async throws -> StreamedOutcome {
        guard store.beginRefresh(of: source.id) else { return .busy }
        defer { store.endRefresh(of: source.id) }
        // A fetch that found nothing is enough: the stream then brings the
        // source's first items.
        guard let state = try await store.fetchState(sourceID: source.id), state.hasFetchedItems || state.lastSuccessAt != nil
        else { return .notFetchedYet }
        var request = Self.request(for: source, direction: .newer, cursor: state.newerCursor, now: now)
        request.isStream = true
        var page = Self.inWindow(FetchedPage(items: items, newer: advancing(state.newerCursor), older: state.olderCursor), for: source, request: request)
        page.isBeforeFirstFetch = !state.hasFetchedItems
        if Self.isUnchanged(page, state: state, direction: .newer, now: now, isStream: true) {
            return .stored(newItems: 0)
        }
        return .stored(newItems: try await store.record(page, for: request, sourceID: source.id))
    }

    /// Items from before `request.notBefore` are dropped, and so is each
    /// item older than its own kind is kept (`InfluxStore.retention(for:)`),
    /// counting ages as `prune` does, so nothing stored here is pruned
    /// straight away: a Sammy feed not yet known to hold posts is fetched
    /// for the article window, and the posts it turns out to hold are
    /// still kept for 7 days only.
    private static func inWindow(_ page: FetchedPage, for source: Source, request: FetchRequest) -> FetchedPage {
        var kept = page
        kept.items = page.items.filter { item in
            item.sourceID == source.id && keeps(item.kind, from: item.retainedFrom, notBefore: request.notBefore, now: request.now)
        }
        return kept
    }

    /// Whether the window keeps an item of `kind` whose age counts from
    /// `retainedFrom` (`Item.retainedFrom`). A connector asks before it
    /// looks anything up for an item, so it sends no request for one that
    /// is dropped here anyway.
    static func keeps(_ kind: Item.Kind, from retainedFrom: Date, notBefore: Date, now: Date) -> Bool {
        retainedFrom >= notBefore && retainedFrom >= now.addingTimeInterval(-InfluxStore.retention(for: kind))
    }

    /// The request for `source`, with the retention window it is kept for.
    public static func request(for source: Source, direction: FetchDirection, cursor: Cursor?, now: Date) -> FetchRequest {
        FetchRequest(direction: direction, cursor: cursor, notBefore: now.addingTimeInterval(-retention(for: source)), now: now)
    }

    /// How far back a source is fetched: as long as the items it holds are
    /// kept (`InfluxStore.retention(for:)`). RSS feeds hold articles and
    /// social sources posts. A Sammy feed holds posts when its list said
    /// so (`Source.itemKind`); one listed as articles, or not classified,
    /// is fetched for the longer article window.
    static func retention(for source: Source) -> TimeInterval {
        switch source.kind {
        case .rss:
            InfluxStore.retention(for: .article)
        case .sammyFeed:
            InfluxStore.retention(for: source.itemKind == .post ? .post : .article)
        case .mastodonHome, .mastodonList, .blueskyFollowing, .blueskyFeed:
            InfluxStore.retention(for: .post)
        }
    }
}
