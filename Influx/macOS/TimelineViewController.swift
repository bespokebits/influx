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
    private let layout = PrecomputedLayout()
    let scrollView = TimelineScrollView()
    private let collectionView = TimelineCollectionView()
    private var dataSource: NSCollectionViewDiffableDataSource<Int, String>!
    private let unreadPill = NSButton(title: "", target: nil, action: nil)
    private let scrollBackButton = NSButton(title: "", target: nil, action: nil)
    private var hud: NSTextField?
    private var liveScrolling = false
    /// A link's request that came before the timeline was on screen.
    private var waitingRequest: TimelineItems.Request?
    /// The Reader panel while it is open, and the constraint it slides by.
    private(set) var reader: ReaderPanel?
    private var readerTrailing: NSLayoutConstraint?
    /// The window's size before the Reader panel opened. A window too narrow
    /// for the panel grows when it opens; closing the panel gives the window
    /// back this width, and this height too unless the reader resized the
    /// window in between. Full screen leaves the window as it is.
    private(set) var sizeBeforeReader: NSSize?
    private var windowResizedWithReader = false
    private var sizeWatch: [any NSObjectProtocol] = []

    init(app: AppModel, viewID: String, jumps: TimelineJumps, items: TimelineItems) {
        self.app = app
        self.jumps = jumps
        self.items = items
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
        scrollView.autoresizingMask = [.width, .height]
        scrollView.contentView.postsBoundsChangedNotifications = true
        container.addSubview(scrollView)

        unreadPill.bezelStyle = .glass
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

        // Left of the unread pill, which keeps its place at the centre: the
        // button shows only above the newest rows, so the pill shows with it.
        scrollBackButton.bezelStyle = .glass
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
            scrollBackButton.trailingAnchor.constraint(equalTo: unreadPill.leadingAnchor, constant: -8),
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
        closeReader(animated: false)
        // The window is going: leave its size alone.
        forgetWindowSize()
        jumps.detach(timeline)
        items.detach(self)
        timeline.stop()
        VideoPlayback.stop()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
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
            // A sheet or the Reader panel from before could hide the row.
            closeSheet()
            closeReader()
            timeline.reveal(key)
        case .notice(let message):
            // Shown over the timeline, so a sheet or the Reader panel from
            // before closes first.
            closeSheet()
            closeReader()
            showNotice(message)
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // Lay out again when the width settles, not on every frame of a live resize.
        guard view.window?.inLiveResize != true else { return }
        updateEnvironment()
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
        guard let window = view.window else { return }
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
        let maxOrigin = timeline.model.totalHeight - clip.bounds.height + insets.bottom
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
        let refresh = reload ? nil : Set(reconfigure)
        for indexPath in collectionView.indexPathsForVisibleItems() where indexPath.item < timeline.model.count {
            guard refresh?.contains(timeline.model.rows[indexPath.item].mergeKey) ?? true else { continue }
            if let item = collectionView.item(at: indexPath) as? TimelineItem { show(item, row: indexPath.item) }
        }
    }

    private func show(_ item: TimelineItem, row index: Int) {
        let actions = timeline.accessibilityActionsSource(forRow: index)
        item.show(timeline.image(forRow: index), label: timeline.accessibilityLabel(forRow: index), actions: { [weak self] in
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
        case .image(let media):
            presentSheet(ImageViewer(media: media) { [weak self] in self?.closeSheet() })
        case .link(let url):
            NSWorkspace.shared.open(url)
        case .article(let row, let url):
            interactions.markRead(row)
            openReader(.article(ArticleDestination(row: row, url: url)))
        case .reader(let destination): openReader(destination)
        case .arrival(let row):
            presentSheet(ArrivalSheet(store: app.store, row: row) { [weak self] in self?.closeSheet() })
        }
    }

    /// Opens the Reader panel on `destination`. With the panel already open
    /// it shows `destination` in place, and the post it already shows
    /// closes it, like a second click on a selected row.
    func openReader(_ destination: ReaderDestination) {
        if let reader {
            if reader.root.identity == destination.identity { closeReader() } else { reader.show(destination) }
            return
        }
        rememberWindowSize()
        let panel = ReaderPanel(root: destination, interactions: interactions) { [weak self] in self?.closeReader() }
        panel.translatesAutoresizingMaskIntoConstraints = false
        // Over the timeline and its pills, under the notice of a refused action.
        view.addSubview(panel, positioned: .below, relativeTo: notice)
        let width = panel.widthAnchor.constraint(equalToConstant: ReaderPanel.preferredWidth)
        width.priority = .defaultHigh
        panel.widthConstraint = width
        let trailing = panel.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        NSLayoutConstraint.activate([
            panel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            panel.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            width,
            panel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.62),
            trailing,
        ])
        // Start just past the window's trailing edge, then slide in.
        view.layoutSubtreeIfNeeded()
        trailing.constant = panel.frame.width + ReaderPanel.shadowReach
        view.layoutSubtreeIfNeeded()
        reader = panel
        readerTrailing = trailing
        slide(trailing, to: 0, opening: true)
    }

    /// Slides the Reader panel out and removes it: closing the page closes
    /// the panel, and no empty panel stays behind.
    func closeReader(animated: Bool = true) {
        guard let panel = reader, let trailing = readerTrailing else { return }
        reader = nil
        readerTrailing = nil
        if let window = view.window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: panel) {
            window.makeFirstResponder(collectionView)
        }
        slide(trailing, to: panel.frame.width + ReaderPanel.shadowReach, opening: false, animated: animated) { [weak self] in
            panel.removeFromSuperview()
            self?.restoreWindowSize()
        }
    }

    /// Notes the window's size as the Reader panel opens, and watches for the
    /// reader resizing the window, or taking it full screen, while it is
    /// open. A panel opened while the last one is still sliding out keeps the
    /// size from before the first.
    private func rememberWindowSize() {
        guard sizeBeforeReader == nil, let window = view.window,
              !window.styleMask.contains(.fullScreen) else { return }
        sizeBeforeReader = window.frame.size
        windowResizedWithReader = false
        let center = NotificationCenter.default
        sizeWatch = [
            center.addObserver(forName: NSWindow.willStartLiveResizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.windowResizedWithReader = true }
            },
            // Full screen keeps its own size, and the window comes out of it
            // at the size it went in at: leave it alone.
            center.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.forgetWindowSize() }
            },
        ]
    }

    private func forgetWindowSize() {
        sizeBeforeReader = nil
        windowResizedWithReader = false
        sizeWatch.forEach { NotificationCenter.default.removeObserver($0) }
        sizeWatch = []
    }

    /// Once the panel is gone, gives the window back its width from before
    /// the panel opened, keeping its top-left corner where it is. Its height
    /// goes back too, unless the reader resized the window in between, when
    /// the height they chose stays. Nothing changes if they took it full
    /// screen in between.
    private func restoreWindowSize() {
        guard reader == nil, let size = sizeBeforeReader else { return }
        let keepHeight = windowResizedWithReader
        forgetWindowSize()
        guard let window = view.window, !window.styleMask.contains(.fullScreen) else { return }
        var frame = window.frame
        let restored = NSSize(width: size.width, height: keepHeight ? frame.height : size.height)
        guard restored != frame.size else { return }
        frame.origin.y += frame.height - restored.height
        frame.size = restored
        window.setFrame(frame, display: true)
    }

    /// Moves the panel by its trailing constraint. Only its place changes,
    /// never its size or the timeline's, so nothing is laid out again.
    private func slide(_ trailing: NSLayoutConstraint, to constant: CGFloat, opening: Bool, animated: Bool = true,
                       completion: (@MainActor () -> Void)? = nil) {
        let still = !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup { context in
            context.duration = still ? 0 : (opening ? 0.3 : 0.24)
            context.timingFunction = opening
                ? CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
                : CAMediaTimingFunction(controlPoints: 0.4, 0, 1, 1)
            context.allowsImplicitAnimation = true
            trailing.animator().constant = constant
        } completionHandler: {
            completion?()
        }
    }

    /// Esc closes the Reader panel when the timeline has the keyboard; the
    /// panel's Close button takes Esc when it does.
    override func cancelOperation(_ sender: Any?) {
        if reader != nil { closeReader() } else { super.cancelOperation(sender) }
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
            openReader(withThread ? .thread(post, boost: boost) : .post(post, boost: boost))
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

    /// The row menu for a right-click at `point`.
    private func itemMenu(at point: NSPoint) -> NSMenu? {
        guard presentedViewControllers?.isEmpty ?? true, let row = timeline.choose(at: point) else { return nil }
        let menu = NSMenu()
        let actions = ItemAction.available(for: row)
        for group in ItemAction.grouped(actions) {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for action in group {
                if action == .share, let url = ItemMenu.originalURL(row) {
                    // The system's Share submenu, listing the services.
                    menu.addItem(NSSharingServicePicker(items: [url]).standardShareMenuItem)
                    continue
                }
                let item = ActionMenuItem(title: action.title(for: row)) { [weak self] in self?.perform(action, on: row) }
                item.image = NSImage(systemSymbolName: action.symbol(for: row), accessibilityDescription: nil)
                menu.addItem(item)
            }
        }
        return menu.items.isEmpty ? nil : menu
    }

    func performOnCurrentRow(_ action: ItemAction) {
        guard presentedViewControllers?.isEmpty ?? true, let row = timeline.currentRow else { return }
        guard action.applies(to: row) else {
            showNotice(ItemMenu.unavailable(action))
            return
        }
        perform(action, on: row)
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
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(ItemMenu.text(of: row), forType: .string)
        case .share:
            guard let url = ItemMenu.originalURL(row), let frame = timeline.visibleFrame(of: row) else { return }
            NSSharingServicePicker(items: [url]).show(relativeTo: frame, of: collectionView, preferredEdge: .minY)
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
    var menuAt: ((NSPoint) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        menuAt?(convert(event.locationInWindow, from: nil))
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

/// A menu item that runs a closure.
private final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func run() {
        handler()
    }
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
    }

    required init?(coder: NSCoder) { fatalError("not used") }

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
