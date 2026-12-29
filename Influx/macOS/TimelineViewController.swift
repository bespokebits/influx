// The timeline on macOS: an NSCollectionView fed diffable snapshots of merge
// keys, with every row's geometry and bitmap made off the main thread
//. TimelineController decides what to show and where; this class
// only puts it on screen.
import AppKit
import SwiftUI
import InfluxKit

final class TimelineViewController: NSViewController, TimelineSurface, ItemMenuTarget {
    private let app: AppModel
    private let timeline: TimelineController
    private let interactions: RowInteractions
    /// A short line about an action that failed.
    /// The note a refused action shows; open to tests.
    let notice = NSTextField(labelWithString: "")
    private var noticeHide: Task<Void, Never>?
    private let jumps: TimelineJumps
    private let items: TimelineItems
    weak var menus: FlatMenus?
    private let layout = PrecomputedLayout()
    let scrollView = TimelineScrollView()
    private let collectionView = TimelineCollectionView()
    private var dataSource: NSCollectionViewDiffableDataSource<Int, String>!
    private let unreadPill = PillButton(title: "", target: nil, action: nil)
    private let scrollBackButton = PillButton(title: "", target: nil, action: nil)
    private var hud: NSTextField?
    private var liveScrolling = false
    /// A link's request that came before the timeline was on screen.
    private var waitingRequest: TimelineItems.Request?
    /// The window's Desk manages expansion and restoration (ADR 0059).
    private let desk: Desk?
    /// The spine beside the timeline while the pane shows beside it, with
    /// its bar over the edge of the open row.
    let spine = SpineView()
    /// Fades the posts into the window's toolbar above them.
    let topEdge = TimelineTopEdge()
    /// A wash over the open row, in the collection view's own coordinates
    /// so it scrolls with the row, never drawn into the row's bitmap.
    let openWash = OpenRowWash()
    private(set) var openRowKey: String?

    init(app: AppModel, viewID: String, jumps: TimelineJumps, items: TimelineItems, desk: Desk? = nil) {
        self.app = app
        self.jumps = jumps
        self.items = items
        self.desk = desk
        timeline = TimelineController(store: app.store, viewID: viewID, opening: app.takeOpening(for: viewID))
        interactions = RowInteractions(app: app)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let container = AppearanceView(frame: NSRect(x: 0, y: 0, width: 720, height: 900))
        container.onAppearanceChange = { [weak self] in self?.updateEnvironment() }

        layout.model = timeline.model
        collectionView.collectionViewLayout = layout
        collectionView.backgroundColors = [Broadsheet.paper]
        collectionView.isSelectable = false
        collectionView.setAccessibilityIdentifier("timeline")
        collectionView.register(TimelineItem.self, forItemWithIdentifier: TimelineItem.identifier)
        // Rows are bitmaps, so one recognizer serves every row: the
        // controller finds what the click reached from the row's geometry.
        collectionView.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(clicked(_:))))
        collectionView.menuAt = { [weak self] point in self?.itemMenu(at: point) }

        scrollView.willScroll = { [weak self] in self?.app.syncReturns?.willScrollTimeline() }
        scrollView.onReaderInput = { [weak self] in self?.timeline.readerWillScroll() }
        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = Broadsheet.paper
        scrollView.frame = container.bounds
        scrollView.contentView.postsBoundsChangedNotifications = true
        container.addSubview(scrollView)
        spine.isHidden = true
        container.addSubview(spine)
        container.addSubview(topEdge)
        openWash.isHidden = true
        collectionView.addSubview(openWash)

        unreadPill.target = self
        unreadPill.action = #selector(showNewest)
        unreadPill.toolTip = "Jump to the newest posts"
        unreadPill.isHidden = true
        unreadPill.setAccessibilityIdentifier("unread-pill")
        unreadPill.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(unreadPill)
        NSLayoutConstraint.activate([
            unreadPill.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            unreadPill.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
        ])

        // Sources have only the scroll-back button. Centre it there.
        scrollBackButton.image = NSImage(systemSymbolName: ScrollBackButton.symbol, accessibilityDescription: nil)
        scrollBackButton.imagePosition = .imageLeading
        scrollBackButton.target = self
        scrollBackButton.action = #selector(showScrollBackPlace)
        scrollBackButton.toolTip = ScrollBackButton.hint
        scrollBackButton.isHidden = true
        scrollBackButton.setAccessibilityIdentifier(ScrollBackButton.identifier)
        scrollBackButton.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(scrollBackButton)
        NSLayoutConstraint.activate([
            SavedView.Scope(viewID: timeline.viewID).isSliceOfAll
                ? scrollBackButton.centerXAnchor.constraint(equalTo: container.centerXAnchor)
                : scrollBackButton.trailingAnchor.constraint(equalTo: unreadPill.leadingAnchor, constant: -8),
            scrollBackButton.centerYAnchor.constraint(equalTo: unreadPill.centerYAnchor),
        ])

        // Body-sized and rounded, so a refused action is seen: the
        // footnote-sized one went unnoticed.
        notice.font = .systemFont(ofSize: NSFont.preferredFont(forTextStyle: .body).pointSize, weight: .semibold)
        notice.textColor = Broadsheet.paper
        notice.drawsBackground = true
        notice.backgroundColor = Broadsheet.ink
        notice.wantsLayer = true
        notice.layer?.cornerRadius = 8
        notice.layer?.masksToBounds = true
        notice.lineBreakMode = .byWordWrapping
        notice.maximumNumberOfLines = 3
        notice.preferredMaxLayoutWidth = 520
        notice.isHidden = true
        notice.setAccessibilityIdentifier("action-notice")
        notice.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(notice)
        NSLayoutConstraint.activate([
            notice.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            notice.bottomAnchor.constraint(equalTo: unreadPill.topAnchor, constant: -12),
        ])

        view = container
        if AppSettings.showScrollDiagnostics { setUpDiagnostics(in: container) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        dataSource = NSCollectionViewDiffableDataSource(collectionView: collectionView) { [weak self] collectionView, indexPath, _ in
            let item = collectionView.makeItem(withIdentifier: TimelineItem.identifier, for: indexPath)
            if let self, let row = item as? TimelineItem {
                self.show(row, row: indexPath.item)
            }
            return item
        }
        NotificationCenter.default.addObserver(self, selector: #selector(clipViewMoved),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(liveScrollStarted),
                                               name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        NotificationCenter.default.addObserver(self, selector: #selector(liveScrollEnded),
                                               name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        NotificationCenter.default.addObserver(self, selector: #selector(liveResizeStarted),
                                               name: NSWindow.willStartLiveResizeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(liveResizeEnded),
                                               name: NSWindow.didEndLiveResizeNotification, object: nil)
        // Row times are drawn into the rows: a new time zone draws them again.
        timeZoneWatch = NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.timeZoneChanged() }
        }

        timeline.surface = self
        jumps.attach(timeline)
        items.attach(self)
        timeline.start()
    }

    /// Stops watching the store and, with diagnostics on, the display link,
    /// which the run loop would otherwise keep alive.
    func tearDown() {
        jumps.detach(timeline)
        items.detach(self)
        timeline.stop()
        VideoPlayback.stop()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if let window = view.window { desk?.window = window }
        updateEnvironment()
        if let request = waitingRequest {
            waitingRequest = nil
            take(request)
        }
    }

    func take(_ request: TimelineItems.Request) {
        // A sheet can only be shown from a view in its window.
        guard viewIfLoaded?.window != nil else {
            waitingRequest = request
            return
        }
        switch request {
        case .open(let row):
            // The link is what the reader asked for now: a sheet still
            // open from before closes first.
            closeSheet()
            if let hit = RowHit.opening(row) { perform(hit) }
        case .reveal(let key):
            // A sheet from before, or the folded pane slid out, could hide
            // the row.
            closeSheet()
            if desk?.arrangement == .folded, desk?.open != nil { desk?.close() }
            timeline.reveal(key)
        case .notice(let message):
            // Shown over the timeline, so a sheet from before closes first,
            // and the folded pane slides back.
            closeSheet()
            if desk?.arrangement == .folded, desk?.open != nil { desk?.close() }
            showNotice(message)
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        layOutSpine()
        placeOpenRowMarks()
        // Lay out again when the width settles, not on every frame of a live resize.
        guard view.window?.inLiveResize != true else { return }
        updateEnvironment()
    }

    // MARK: - The Desk's spine

    /// Shows or hides the spine, and marks the row the pane's page came
    /// from. The bar never takes width from the bitmap.
    func showDesk(spine shows: Bool, openRowKey key: String?) {
        loadViewIfNeeded()
        let changed = spine.isHidden == shows
        openRowKey = key
        spine.isHidden = !shows
        if changed { layOutSpine() }
        placeOpenRowMarks()
    }

    private func layOutSpine() {
        let bounds = view.bounds
        if scrollView.frame != bounds { scrollView.frame = bounds }
        spine.frame = CGRect(x: bounds.maxX - 3, y: 0, width: 3, height: bounds.height)
        topEdge.frame = CGRect(x: 0, y: bounds.maxY - TimelineTopEdge.height, width: bounds.width, height: TimelineTopEdge.height)
    }

    /// Puts the wash over the open row and the spine's bar level with it.
    /// Called as the timeline scrolls: it moves two views, and writes no
    /// state.
    private func placeOpenRowMarks() {
        guard let key = openRowKey, let index = timeline.model.index(of: key) else {
            openWash.isHidden = true
            spine.mark(nil)
            return
        }
        let frame = timeline.model.frame(ofRow: index)
        openWash.frame = frame
        openWash.isHidden = false
        spine.mark(spine.isHidden ? nil : collectionView.convert(frame, to: spine))
    }

    private var rowsHeld = false
    private var measuresLater = false

    /// While the divider is dragged the rows keep their width, as in a live
    /// resize of the window. They are laid out once, when it stops.
    func holdRows(_ held: Bool) {
        guard rowsHeld != held else { return }
        rowsHeld = held
        timeline.monitor?.isResizing = held
        if !held {
            timeline.monitor?.exclude()
            updateEnvironment()
        }
    }

    @objc private func liveResizeStarted(_ notification: Notification) {
        guard notification.object as? NSWindow === view.window else { return }
        timeline.monitor?.isResizing = true
    }

    @objc private func liveResizeEnded(_ notification: Notification) {
        guard notification.object as? NSWindow === view.window else { return }
        timeline.monitor?.isResizing = false
        timeline.monitor?.exclude()
        updateEnvironment()
    }

    @objc private func liveScrollStarted() {
        liveScrolling = true
    }

    @objc private func liveScrollEnded() {
        liveScrolling = false
    }

    @objc private func clipViewMoved() {
        timeline.scrolled()
        if !spine.isHidden, openRowKey != nil { placeOpenRowMarks() }
    }

    @objc private func showNewest() {
        timeline.jumpToNewest()
    }

    private var timeZoneWatch: (any NSObjectProtocol)?

    private func timeZoneChanged() {
        // The zone is cached until told otherwise.
        NSTimeZone.resetSystemTimeZone()
        updateEnvironment()
    }

    private func updateEnvironment() {
        guard let window = view.window, !rowsHeld else { return }
        if desk?.resizing == true {
            // The columns are still being arranged. Measure once they have
            // been: closing the page after a drag of the divider gives the
            // timeline another width, and no layout has to follow this one.
            guard !measuresLater else { return }
            measuresLater = true
            Task { [weak self] in
                guard let self else { return }
                measuresLater = false
                view.window?.layoutIfNeeded()
                updateEnvironment()
            }
            return
        }
        timeline.use(RowEnvironment(
            width: scrollView.contentSize.width,
            scale: window.backingScaleFactor,
            dark: view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
            typography: Typography(),
            colorSpace: (window.colorSpace?.cgColorSpace?.name as String?) ?? CGColorSpace.sRGB as String
        ))
    }

    // MARK: - TimelineSurface

    var viewportTop: CGFloat {
        scrollView.contentView.bounds.minY + scrollView.contentInsets.top
    }

    var viewportHeight: CGFloat {
        scrollView.contentView.bounds.height - scrollView.contentInsets.top - scrollView.contentInsets.bottom
    }

    /// Trackpad and Magic Mouse scrolls, momentum included. A wheel scroll
    /// moves in steps between which nothing is in motion.
    var isScrolling: Bool { liveScrolling }

    /// Trackpad scrolls are live scrolls; a wheel notch, a scrolling key
    /// or the scroller is marked by the view that handles it. A click, or
    /// any other key, that leads to a relayout is not the reader moving.
    var isReaderInput: Bool { liveScrolling || scrollView.handledReaderInputRecently }

    func setViewportTop(_ y: CGFloat, animated: Bool) {
        let insets = scrollView.contentInsets
        let clip = scrollView.contentView
        let maxOrigin = timeline.model.contentHeight - clip.bounds.height + insets.bottom
        let origin = NSPoint(x: 0, y: max(-insets.top, min(y - insets.top, maxOrigin)))
        // Only animate while the window can actually be seen: an occluded or
        // sleeping display stalls AppKit's clip-view animation.
        let canAnimate = animated && (view.window.map {
            $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible)
        } ?? false)
        if canAnimate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                clip.animator().setBoundsOrigin(origin)
            } completionHandler: { [weak self] in
                guard let self else { return }
                self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
            }
        } else {
            // `clip.scroll(to:)` does not cancel an in-flight
            // `clip.animator().setBoundsOrigin(_:)` animation; without a
            // zero-duration animation group first, a pending animation snaps
            // the clip view back to its earlier target when it finishes.
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                clip.animator().setBoundsOrigin(origin)
            }
            clip.scroll(to: origin)
        }
        scrollView.reflectScrolledClipView(clip)
    }

    func show(_ keys: [String], reload: Bool, reconfigure: [String]) async {
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(keys)
        // AppKit has no reload-data variant; a full relayout keeps the same
        // keys, so this diff is cheap, and visible items are refreshed below.
        dataSource.apply(snapshot, animatingDifferences: false)
        layout.invalidateLayout()
        collectionView.layoutSubtreeIfNeeded()
        placeOpenRowMarks()
        let refresh = reload ? nil : Set(reconfigure)
        for indexPath in collectionView.indexPathsForVisibleItems() where indexPath.item < timeline.model.count {
            guard refresh?.contains(timeline.model.rows[indexPath.item].mergeKey) ?? true else { continue }
            if let item = collectionView.item(at: indexPath) as? TimelineItem { show(item, row: indexPath.item) }
        }
    }

    private func show(_ item: TimelineItem, row index: Int) {
        let actions = timeline.accessibilityActionsSource(forRow: index)
        item.show(timeline.image(forRow: index), label: timeline.accessibilityLabelSource(forRow: index), actions: { [weak self] in
            actions().map { action in
                NSAccessibilityCustomAction(name: action.name) {
                    self?.perform(action.hit)
                    return true
                }
            }
        })
    }

    func refreshCell(_ key: String) {
        guard let index = timeline.model.index(of: key),
              let item = collectionView.item(at: IndexPath(item: index, section: 0)) as? TimelineItem
        else { return }
        show(item, row: index)
    }

    /// The hitch counter's text, when scroll diagnostics are on.
    var diagnosticsText: String? { hud?.stringValue }

    func setViewUnread(_ count: Int) { timeline.setViewUnread(count) }

    func showUnread(_ count: Int) {
        unreadPill.title = "\(count) unread"
        unreadPill.isHidden = count == 0
    }

    func showScrollBack(_ label: ScrollBackButton.Label?) {
        if let label {
            scrollBackButton.title = ScrollBackButton.title(for: label)
            scrollBackButton.setAccessibilityLabel(ScrollBackButton.accessibilityLabel(for: label))
        }
        scrollBackButton.isHidden = label == nil
    }

    @objc private func showScrollBackPlace() {
        timeline.jumpToScrollBack()
    }

    /// A wash over a Find result that fades, in the collection view's own
    /// coordinates so it scrolls with the row. It takes no clicks.
    func flash(_ frame: CGRect) {
        let mark = FindHighlight(frame: frame)
        collectionView.addSubview(mark)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 1.8
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.7, 0, 1, 1)
            mark.animator().alphaValue = 0
        } completionHandler: {
            mark.removeFromSuperview()
        }
    }

    // MARK: - Clicks

    @objc private func clicked(_ click: NSClickGestureRecognizer) {
        guard menus?.active == nil else { return }
        guard presentedViewControllers?.isEmpty ?? true else { return }
        let point = click.location(in: collectionView)
        timeline.choose(at: point)
        guard let hit = timeline.hit(at: point) else { return }
        perform(hit)
    }

    private func perform(_ hit: RowHit) {
        switch hit {
        case .action(.thread, let row), .thread(let row):
            openPost(row, withThread: true)
        case .post(let row):
            openPost(row, withThread: false)
        case .action(let action, let row):
            guard let toggle = action.toggle else { return }
            Task {
                if let message = await interactions.toggle(toggle, on: row) { showNotice(message) }
            }
        case .video(let media):
            VideoPlayback.play(media, from: nil)
        case .image(let pictures):
            guard let window = view.window, presentedViewControllers?.isEmpty ?? true else { return }
            presentAsSheet(PictureSheet(pictures, in: window))
        case .link(let url):
            NSWorkspace.shared.open(url)
        case .article(let row, let url):
            interactions.markRead(row)
            openReader(.article(ArticleDestination(row: row, url: url)), from: row)
        case .reader(let destination): openReader(destination)
        case .translation(let row, let quote):
            timeline.switchTranslation(row, quote: quote)
        case .arrival(let row):
            presentSheet(ArrivalSheet(store: app.store, row: row) { [weak self] in self?.closeSheet() })
        }
    }

    /// Opens the Reader on `destination` in the Desk's pane, from the row
    /// with its merge key. The page already open, opened again, closes,
    /// like a second click on a selected row.
    func openReader(_ destination: ReaderDestination, from row: TimelineRow? = nil) {
        if let desk {
            desk.window = view.window
            desk.show(destination, rowKey: row?.mergeKey)
        } else {
            presentSheet(ReaderSheet(root: destination, interactions: interactions) { [weak self] in self?.closeSheet() })
        }
    }

    /// Esc closes the page in the pane when the timeline has the keyboard;
    /// the pane's Close button takes Esc when it does.
    override func cancelOperation(_ sender: Any?) {
        if let desk, desk.open != nil { desk.close() } else { super.cancelOperation(sender) }
    }

    /// The row's post in the Reader: with its thread, or on its own.
    private func openPost(_ row: TimelineRow, withThread: Bool) {
        Task { [weak self] in
            guard let self else { return }
            guard let post = await interactions.threadPost(for: row) else {
                showNotice("This post is no longer on this device.")
                return
            }
            let boost = ReaderBoost.line(for: row)
            openReader(withThread ? .thread(post, boost: boost) : .post(post, boost: boost), from: row)
        }
    }

    private func presentSheet(_ content: some View) {
        guard presentedViewControllers?.isEmpty ?? true else { return }
        presentAsSheet(NSHostingController(rootView: content))
    }

    private func closeSheet() {
        presentedViewControllers?.forEach { dismiss($0) }
    }

    /// Shows `message` over the timeline for a few seconds.
    func showNotice(_ message: String) {
        notice.stringValue = "  \(message)  "
        notice.isHidden = false
        NSAccessibility.post(element: notice, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        noticeHide?.cancel()
        noticeHide = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.notice.isHidden = true
        }
    }

    // MARK: - Item menu

    private func itemMenu(at point: NSPoint) {
        guard presentedViewControllers?.isEmpty ?? true, let row = timeline.choose(at: point) else { return }
        let local = view.convert(point, from: collectionView)
        let origin = CGPoint(x: local.x, y: view.isFlipped ? local.y : view.bounds.maxY - local.y)
        menus?.showActions(for: row, at: origin) { [weak self] action in
            self?.perform(action, on: row)
        }
    }

    func performOnCurrentRow(_ action: ItemAction) {
        guard presentedViewControllers?.isEmpty ?? true, let row = timeline.currentRow else { return }
        guard action.applies(to: row) else {
            showNotice(ItemMenu.unavailable(action))
            return
        }
        perform(action, on: row)
    }

    /// Asks about reporting the row's post or blocking its author.
    private func moderate(_ row: TimelineRow, _ request: @escaping (Item) -> ModerationRequest) {
        Task {
            guard let post = await interactions.moderatedPost(for: row) else {
                showNotice("This post is no longer on this device.")
                return
            }
            presentSheet(ModerationSheet(request: request(post), interactions: interactions) { [weak self] in self?.closeSheet() } done: { [weak self] in
                self?.showNotice($0)
            })
        }
    }

    private func perform(_ action: ItemAction, on row: TimelineRow) {
        switch action {
        case .openOriginal:
            if let url = ItemMenu.originalURL(row) {
                if row.kind == .article { interactions.markRead(row) }
                NSWorkspace.shared.open(url)
            }
        case .openThread:
            openPost(row, withThread: true)
        case .openAuthor:
            if let url = RowText.profileURL(row) { NSWorkspace.shared.open(url) }
        case .bookmark:
            Task {
                if let message = await interactions.toggle(.bookmark, on: row) { showNotice(message) }
            }
        case .copyLink:
            guard let url = ItemMenu.originalURL(row) else { return }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(url.absoluteString, forType: .URL)
            pasteboard.setString(url.absoluteString, forType: .string)
        case .copyText:
            Pasteboard.copy(ItemMenu.text(of: row))
        case .share:
            guard let url = ItemMenu.originalURL(row), let frame = timeline.visibleFrame(of: row) else { return }
            NSSharingServicePicker(items: [url]).show(relativeTo: frame, of: collectionView, preferredEdge: .minY)
        case .report:
            moderate(row) { .report($0) }
        case .block:
            moderate(row) { .block($0) }
        case .mute:
            Task {
                guard let post = await interactions.moderatedPost(for: row) else { return }
                showNotice(await interactions.mute(authorOf: post))
            }
        case .details:
            presentSheet(RowDetailsScreen(store: app.store, row: row) { [weak self] in self?.closeSheet() })
        }
    }

    // MARK: - Scroll diagnostics

    private func setUpDiagnostics(in container: NSView) {
        let hud = NSTextField(wrappingLabelWithString: "")
        hud.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        hud.textColor = .white
        hud.drawsBackground = true
        hud.backgroundColor = NSColor.black.withAlphaComponent(0.72)
        hud.isSelectable = false
        hud.translatesAutoresizingMaskIntoConstraints = false
        hud.setAccessibilityIdentifier("hitch-hud")
        hud.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(resetDiagnostics)))
        container.addSubview(hud)
        self.hud = hud
        var constraints = [
            hud.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 8),
            hud.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
        ]

        if app.addSampleRows != nil {
            let add = NSButton(title: "+20", target: self, action: #selector(addSampleRows))
            add.bezelStyle = .glass
            add.setAccessibilityIdentifier("add-newer")
            add.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(add)
            constraints += [
                add.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
                add.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
            ]
        }
        NSLayoutConstraint.activate(constraints)

        let monitor = HitchMonitor { [weak self] text in self?.hud?.stringValue = text }
        timeline.monitor = monitor
        monitor.start(in: container)
    }

    @objc private func addSampleRows() {
        guard let add = app.addSampleRows else { return }
        Task { await add() }
    }

    @objc func resetDiagnostics() {
        timeline.resetDiagnostics()
    }
}

/// The timeline's collection view, which asks for a row's menu on a
/// right-click or Control-click, and marks a scrolling key as the reader's.
private final class TimelineCollectionView: NSCollectionView {
    var menuAt: ((NSPoint) -> Void)?

    override func rightMouseDown(with event: NSEvent) {
        menuAt?(convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            menuAt?(convert(event.locationInWindow, from: nil))
        } else {
            super.mouseDown(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        if let key = event.charactersIgnoringModifiers?.unicodeScalars.first, Self.scrollingKeys.contains(Int(key.value)) {
            // Not under the "Syncing in Progress" screen.
            guard !SyncingGate.holdsTimeline else { return }
            (enclosingScrollView as? TimelineScrollView)?.noteReaderInput()
        }
        super.keyDown(with: event)
    }

    private static let scrollingKeys: Set<Int> = [
        NSUpArrowFunctionKey, NSDownArrowFunctionKey, NSPageUpFunctionKey, NSPageDownFunctionKey,
        NSHomeFunctionKey, NSEndFunctionKey, 0x20,
    ]
}

/// The timeline's scroll view. A notched mouse wheel moves as far per notch
/// as it does in Safari: AppKit's default line scroll is a quarter of that,
/// which makes a long timeline a slog to wheel through. Trackpads and the
/// Magic Mouse send precise pixel deltas, which ignore the line scroll, so
/// they feel the same as before.
final class TimelineScrollView: NSScrollView {
    /// Points per wheel line, WebKit's pixelsPerLineStep. The system's
    /// scrolling-speed setting and wheel acceleration still apply on top.
    static let wheelLineScroll: CGFloat = 40

    var willScroll: (() -> Void)?
    var onReaderInput: (() -> Void)?
    private var discardsGesture = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        verticalLineScroll = Self.wheelLineScroll
        let scroller = TimelineScroller()
        scroller.willScroll = { [weak self] in self?.willScroll?() }
        scroller.onReaderInput = { [weak self] in self?.noteReaderInput() }
        verticalScroller = scroller
        super.scrollerStyle = .overlay
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Always the overlay scroller, as on a trackpad: a slim knob over the
    /// rows while they scroll, with no track and no gutter beside them. A
    /// Mac set to show scroll bars always, or with a mouse attached, asks
    /// for the legacy one, whose grey track doesn't belong in the Line look
    /// (ADR 0060).
    override var scrollerStyle: NSScroller.Style {
        get { super.scrollerStyle }
        set { super.scrollerStyle = .overlay }
    }

    /// Until when a scroll counts as the reader's: a moment after a wheel
    /// notch or a scrolling key, so the scroll it starts, animated or not,
    /// is theirs, and a relayout at any other time isn't.
    private var readerInputUntil = ContinuousClock.now

    var handledReaderInputRecently: Bool {
        (verticalScroller as? TimelineScroller)?.isTracking == true || ContinuousClock.now < readerInputUntil
    }

    func noteReaderInput() {
        onReaderInput?()
        readerInputUntil = .now + .milliseconds(500)
    }

    override func scrollWheel(with event: NSEvent) {
        // The "Syncing in Progress" screen covers the timeline: a scroll
        // now would start from a place another device may have moved on from.
        let phased = !event.phase.isEmpty || !event.momentumPhase.isEmpty
        if !phased || event.phase.contains(.began) { discardsGesture = false }
        if event.momentumPhase.isEmpty, event.scrollingDeltaY != 0 { willScroll?() }
        if SyncingGate.holdsTimeline {
            discardsGesture = phased
            return
        }
        // A gesture that began on the stale place must not fling from
        // the restored place if its momentum outlasts the cover.
        guard !discardsGesture else { return }
        if event.scrollingDeltaY != 0 { noteReaderInput() }
        super.scrollWheel(with: event)
    }
}

/// The timeline's scroller. A click in its track or a drag of its knob is
/// the reader moving, for as long as the mouse is down and a moment after.
final class TimelineScroller: NSScroller {
    var willScroll: (() -> Void)?
    var onReaderInput: (() -> Void)?
    private(set) var isTracking = false

    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func mouseDown(with event: NSEvent) {
        willScroll?()
        guard !SyncingGate.holdsTimeline else { return }
        isTracking = true
        onReaderInput?()
        // Tracks the click or drag until the mouse goes up.
        super.mouseDown(with: event)
        isTracking = false
        onReaderInput?()
    }
}

/// The controller's root view; it reports light and dark mode changes so the
/// rows can be drawn again.
private final class AppearanceView: NSView {
    var onAppearanceChange: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
}

/// The fading wash over a Find result.
private final class FindHighlight: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(0.25).cgColor
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}


/// The Desk's spine (ADR 0059): a dark
/// bar level with the row open in the pane.
final class SpineView: NSView {
    private let bar = CALayer()
    /// Where the bar is, for tests; nil while it is hidden.
    private(set) var barFrame: NSRect?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        bar.cornerRadius = 2.5
        bar.isHidden = true
        layer?.addSublayer(bar)
        setAccessibilityIdentifier("desk-spine")
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            bar.backgroundColor = Broadsheet.ink.cgColor
        }
    }

    /// Puts the bar level with `row`, in this view's coordinates; nil
    /// hides it.
    func mark(_ row: NSRect?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let row {
            let frame = NSRect(x: 0, y: row.minY, width: bounds.width, height: row.height)
            bar.frame = frame
            bar.isHidden = false
            barFrame = frame
        } else {
            bar.isHidden = true
            barFrame = nil
        }
        CATransaction.commit()
    }
}

/// The wash over the row open in the pane. It takes no clicks.
final class OpenRowWash: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.zPosition = 5
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Broadsheet.ink.withAlphaComponent(0.05).cgColor
        }
    }
}

/// The unread pill and the scroll-back button: solid ink with the sheet's
/// colour for their words, as on iPhone (influx-dev#518).
final class PillButton: NSButton {
    override init(frame: NSRect) {
        super.init(frame: frame)
        setUp()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    private func setUp() {
        isBordered = false
        contentTintColor = Broadsheet.paper
        font = .systemFont(ofSize: 13, weight: .semibold)
        imageHugsTitle = true
    }

    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(width: size.width + 30, height: max(30, size.height + 12))
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        (isHighlighted ? Broadsheet.ink.withAlphaComponent(0.85) : Broadsheet.ink).setFill()
        path.fill()
        super.draw(dirtyRect)
    }
}
