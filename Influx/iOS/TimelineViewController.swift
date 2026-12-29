// The timeline on iOS: a UICollectionView fed diffable snapshots of merge
// keys, with every row's geometry and bitmap made off the main thread
//. TimelineController decides what to show and where; this class
// only puts it on screen.
import SwiftUI
import UIKit
import InfluxKit

final class TimelineViewController: UIViewController, UICollectionViewDelegate, UIGestureRecognizerDelegate, TimelineSurface, ItemMenuTarget {
    private let app: AppModel
    private let timeline: TimelineController
    private let interactions: RowInteractions
    /// A short line about an action that failed.
    private let notice = UILabel()
    private var noticeHide: Task<Void, Never>?
    private let jumps: TimelineJumps
    private let items: TimelineItems
    weak var menus: FlatMenus?
    private let layout = PrecomputedLayout()
    private var collectionView: TimelineCollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private let unreadPill = UIButton(configuration: .filled())
    private let scrollBackButton = UIButton(configuration: .filled())
    /// The scroll-back button and the unread pill, centred at the bottom.
    private let bottomButtons = UIStackView()
    private let pullRefresh = PullRefreshMark.Refresh()
    /// The mark below the last row, made on the first pull.
    private var pullMarkView: PullRingView?
    private var isPullRefreshing = false
    private var hud: UILabel?
    /// Perf runs: whether the launch time to the first rows is recorded.
    private var launchTimed = false
    /// A link's request that came before the timeline was on screen.
    private var waitingRequest: TimelineItems.Request?
    /// The window's Desk: where pages open while it shows a reading pane.
    private let desk: Desk?
    /// The spine beside the timeline while the Desk shows the pane, with
    /// its bar over the edge of the open row (ADR 0059).
    private let spine = SpineView()
    /// A wash over the open row, in the collection view's own coordinates
    /// so it scrolls with the row, never drawn into the row's bitmap.
    private let openWash = UIView()
    private var openRowKey: String?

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

    override func viewDidLoad() {
        super.viewDidLoad()
        LaunchClock.mark("view")
        view.backgroundColor = Broadsheet.paper

        layout.model = timeline.model
        collectionView = TimelineCollectionView(frame: view.bounds, collectionViewLayout: layout)
        collectionView.onReaderInput = { [weak self] in self?.timeline.readerWillScroll() }
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = Broadsheet.paper
        collectionView.accessibilityIdentifier = "timeline"
        collectionView.delegate = self
        // Cell setup is a bitmap swap, so there's nothing to gain from UIKit
        // configuring cells early, and a late bitmap must find its cell visible.
        collectionView.isPrefetchingEnabled = false
        view.addSubview(collectionView)
        spine.isHidden = true
        view.addSubview(spine)
        openWash.isUserInteractionEnabled = false
        openWash.backgroundColor = Broadsheet.ink.withAlphaComponent(0.05)
        openWash.layer.zPosition = 5
        openWash.isHidden = true
        openWash.accessibilityIdentifier = "open-row-wash"
        collectionView.addSubview(openWash)
        // Rows are bitmaps, so one recognizer serves every row: the
        // controller finds what the tap reached from the row's geometry.
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        collectionView.addGestureRecognizer(tap)
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.delegate = self
        collectionView.addGestureRecognizer(press)
        tap.require(toFail: press)
        let secondary = UITapGestureRecognizer(target: self, action: #selector(pressed(_:)))
        secondary.buttonMaskRequired = .secondary
        secondary.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        secondary.delegate = self
        collectionView.addGestureRecognizer(secondary)

        let registration = UICollectionView.CellRegistration<TimelineCell, String> { [weak self] cell, indexPath, _ in
            guard let self else { return }
            self.show(cell, row: indexPath.item)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, key in
            collectionView.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: key)
        }

        setUpUnreadPill()
        setUpScrollBackButton()
        setUpNotice()
        setUpPullToRefresh()
        if AppSettings.showScrollDiagnostics { setUpDiagnostics() }

        // Row times are drawn into the rows: a new time zone draws them again.
        timeZoneWatch = NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.timeZoneChanged() }
        }

        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self, UITraitDisplayScale.self]) {
            (self: Self, _: UITraitCollection) in
            self.updateEnvironment()
            self.arrangeBottomButtons()
        }

        timeline.surface = self
        jumps.attach(timeline)
        items.attach(self)
        startLaunchTiming()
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

    /// Back from the full-screen player: stop the video, which would
    /// otherwise keep playing sound behind the timeline.
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if presentedViewController == nil {
            VideoPlayback.stop()
        }
        if let request = waitingRequest {
            waitingRequest = nil
            take(request)
        }
    }

    /// The first point where the view is in its window with real traits.
    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        updateEnvironment()
        arrangeBottomButtons()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layOutSpine()
        updateEnvironment()
        placeRefreshIndicator()
        placeOpenRowMarks()
    }

    // MARK: - The Desk's spine

    /// Shows or hides the spine, and marks the row the pane's page came
    /// from. The bar never takes width from the bitmap.
    func showDesk(spine shows: Bool, openRowKey key: String?) {
        loadViewIfNeeded()
        let changed = spine.isHidden == shows
        openRowKey = key
        spine.isHidden = !shows
        if changed { view.setNeedsLayout() }
        placeOpenRowMarks()
    }

    private func layOutSpine() {
        let bounds = view.bounds
        if collectionView.frame != bounds { collectionView.frame = bounds }
        spine.frame = CGRect(x: bounds.maxX - 3, y: 0, width: 3, height: bounds.height)
    }

    /// How wide the Desk lays out posts, and whether the divider is moving.
    private var postWidth: Double?
    private var rowsHeld = false

    /// Lays out posts `postWidth` wide, or as wide as the timeline allows.
    /// While the divider is dragged (`held`) they keep their width; they
    /// are laid out once, when it stops.
    func sizeRows(postWidth: Double?, held: Bool) {
        guard self.postWidth != postWidth || rowsHeld != held else { return }
        self.postWidth = postWidth
        if rowsHeld != held {
            rowsHeld = held
            timeline.monitor?.isResizing = held
            if !held { timeline.monitor?.exclude() }
        }
        updateEnvironment()
    }

    /// Puts the wash over the open row and the spine's bar level with it.
    /// Called as the timeline scrolls: it moves two views, and writes no
    /// state.
    private func placeOpenRowMarks() {
        guard collectionView != nil else { return }
        guard let key = openRowKey, let index = timeline.model.index(of: key) else {
            openWash.isHidden = true
            spine.mark(nil)
            return
        }
        let frame = layout.centered(timeline.model.frame(ofRow: index))
        openWash.frame = frame
        openWash.isHidden = false
        spine.mark(spine.isHidden ? nil : collectionView.convert(frame, to: spine))
    }

    /// An overlay intercepts new touches. Stop a fling that began before
    /// the return as well, so it cannot carry the restored row away.
    func holdScrollingForSync(_ held: Bool) {
        loadViewIfNeeded()
        guard collectionView.isScrollEnabled == held else { return }
        if held { collectionView.stopScrollingAndZooming() }
        collectionView.isScrollEnabled = !held
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        timeline.readerWillScroll()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        timeline.scrolled()
        showPullProgress()
        if !spine.isHidden, openRowKey != nil { placeOpenRowMarks() }
    }

    /// The status bar goes to the marker or the newest rows, not the oldest.
    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        // The jump itself is refused under the syncing screen too.
        guard !SyncingGate.holdsTimeline else { return false }
        timeline.statusBarTapped()
        return false
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard pastNewestEdge >= Self.pullDistance, !isPullRefreshing else { return }
        refreshFromPull()
        // Settle with the indicator's space showing, not back on the last row.
        let insets = collectionView.adjustedContentInset
        targetContentOffset.pointee.y = max(-insets.top, collectionView.contentSize.height - collectionView.bounds.height + insets.bottom)
    }

    /// The environment last kept for the next launch.
    private var remembered: RowEnvironment?
    private var timeZoneWatch: (any NSObjectProtocol)?

    private func timeZoneChanged() {
        // The zone is cached until told otherwise.
        NSTimeZone.resetSystemTimeZone()
        updateEnvironment()
    }

    private func updateEnvironment() {
        // Before the view is in a window its traits are placeholders, and
        // laying out for them would be thrown away a moment later.
        guard collectionView != nil, let window = view.window, !rowsHeld else { return }
        let environment = RowEnvironment(
            width: postWidth ?? DeskLayout.postWidth(in: collectionView.bounds.width),
            scale: traitCollection.displayScale,
            dark: traitCollection.userInterfaceStyle == .dark,
            typography: Typography(traits: traitCollection)
        )
        timeline.use(environment)
        // Layout passes come often; the next launch's guess changes rarely.
        if environment != remembered, environment.width > 0, let screen = window.windowScene?.screen {
            remembered = environment
            TimelineOpening.remember(environment, screenHeight: screen.bounds.height)
        }
    }

    // MARK: - TimelineSurface

    var viewportTop: CGFloat {
        collectionView.contentOffset.y + collectionView.adjustedContentInset.top
    }

    var viewportHeight: CGFloat {
        collectionView.bounds.height - collectionView.adjustedContentInset.top - collectionView.adjustedContentInset.bottom
    }

    var isScrolling: Bool {
        collectionView.isTracking || collectionView.isDragging || collectionView.isDecelerating
    }

    /// A touch scroll, or a VoiceOver, Switch Control or keyboard scroll,
    /// which move the view without a touch.
    var isReaderInput: Bool {
        collectionView.isDragging || collectionView.isDecelerating || collectionView.handledReaderInputRecently
    }

    func setViewportTop(_ y: CGFloat, animated: Bool) {
        let insets = collectionView.adjustedContentInset
        let maxOffset = collectionView.contentSize.height - collectionView.bounds.height + insets.bottom
        let offset = max(-insets.top, min(y - insets.top, maxOffset))
        collectionView.setContentOffset(CGPoint(x: 0, y: offset), animated: animated)
    }

    func show(_ keys: [String], reload: Bool, reconfigure: [String]) async {
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(keys)
        // The completion-handler forms apply at once on the main thread;
        // awaiting the async forms would wait a turn of the main thread.
        if reload {
            dataSource.applySnapshotUsingReloadData(snapshot, completion: nil)
        } else {
            let existing = Set(dataSource.snapshot().itemIdentifiers)
            let refresh = reconfigure.filter { existing.contains($0) }
            if !refresh.isEmpty { snapshot.reconfigureItems(refresh) }
            dataSource.apply(snapshot, animatingDifferences: false, completion: nil)
        }
        layout.invalidateLayout()
        collectionView.layoutIfNeeded()
        placeRefreshIndicator()
        placeOpenRowMarks()
        timeLaunchIfDrawn()
    }

    var visibleRowsDrawn: Bool {
        let cells = collectionView.visibleCells
        return !cells.isEmpty && cells.allSatisfy { ($0 as? TimelineCell)?.contentView.layer.contents != nil }
    }

    /// Perf runs: once every visible row has its bitmap, waits for the next
    /// frame, the one that puts them on screen, and records the time since
    /// launch in the timeline's accessibility value for the launch test.
    /// Media inside a row may still be paper; its text is drawn.
    private func timeLaunchIfDrawn() {
        guard AppSettings.perfStore, !launchTimed, visibleRowsDrawn else { return }
        launchTimed = true
        LaunchClock.mark("drawn")
    }

    /// Perf runs: checks every frame until the first rows are drawn (they
    /// can go in during a layout pass, before their cells exist), then
    /// records the frame after, the one that shows them.
    private func startLaunchTiming() {
        guard AppSettings.perfStore else { return }
        let link = CADisplayLink(target: self, selector: #selector(launchFrame(_:)))
        link.add(to: .main, forMode: .common)
    }

    @objc private func launchFrame(_ link: CADisplayLink) {
        guard launchTimed else {
            timeLaunchIfDrawn()
            return
        }
        link.invalidate()
        guard let ms = LaunchClock.millisecondsSinceAppStart() else { return }
        collectionView.accessibilityValue = String(format: "first rows %.0f ms · ", ms) + LaunchClock.breakdown
    }

    func refreshCell(_ key: String) {
        guard let index = timeline.model.index(of: key),
              let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? TimelineCell
        else { return }
        show(cell, row: index)
        timeLaunchIfDrawn()
    }

    private func show(_ cell: TimelineCell, row index: Int) {
        let actions = timeline.accessibilityActionsSource(forRow: index)
        cell.show(timeline.image(forRow: index), scale: traitCollection.displayScale,
                  label: timeline.accessibilityLabelSource(forRow: index),
                  actions: { [weak self] in
                      actions().map { action in
                          UIAccessibilityCustomAction(name: action.name) { _ in
                              self?.perform(action.hit)
                              return true
                          }
                      }
                  })
    }

    func setViewUnread(_ count: Int) { timeline.setViewUnread(count) }

    func showUnread(_ count: Int) {
        unreadPill.configuration?.title = "\(count) unread"
        unreadPill.isHidden = count == 0
    }

    func showScrollBack(_ label: ScrollBackButton.Label?) {
        if let label {
            scrollBackButton.configuration?.title = ScrollBackButton.title(for: label)
            scrollBackButton.accessibilityLabel = ScrollBackButton.accessibilityLabel(for: label)
        }
        scrollBackButton.isHidden = label == nil
    }

    /// A wash over a Find result that fades, in the collection view's own
    /// coordinates so it scrolls with the row. It takes no touches.
    func flash(_ frame: CGRect) {
        let mark = UIView(frame: layout.centered(frame))
        mark.isUserInteractionEnabled = false
        mark.backgroundColor = UIColor.systemYellow.withAlphaComponent(0.25)
        mark.accessibilityIdentifier = "find-highlight"
        mark.layer.zPosition = 10
        collectionView.addSubview(mark)
        UIView.animate(withDuration: 1.2, delay: 0.6, options: [.allowUserInteraction]) {
            mark.alpha = 0
        } completion: { _ in
            mark.removeFromSuperview()
        }
    }

    // MARK: - Taps

    /// A tap that stops a fling only stops it.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        !collectionView.isDecelerating
    }

    /// Ignore the margins and map both taps and long presses to the same
    /// bitmap coordinates, even while older rows are awaiting a resize.
    private func postPoint(_ point: CGPoint) -> CGPoint? {
        guard timeline.model.count > 0 else { return nil }
        let row = timeline.model.row(at: point.y)
        let frame = layout.centered(timeline.model.frame(ofRow: row))
        guard frame.contains(point) else { return nil }
        return CGPoint(x: point.x - frame.minX, y: point.y)
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        guard presentedViewController == nil, let point = postPoint(tap.location(in: collectionView)) else { return }
        timeline.choose(at: point)
        guard let hit = timeline.hit(at: point) else { return }
        perform(hit)
    }

    private func perform(_ hit: RowHit) {
        guard presentedViewController == nil else { return }
        switch hit {
        case .action(.thread, let row), .thread(let row):
            openPost(row, withThread: true)
        case .post(let row):
            openPost(row, withThread: false)
        case .action(let action, let row):
            guard let toggle = action.toggle else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            Task {
                if let message = await interactions.toggle(toggle, on: row) { showNotice(message) }
            }
        case .video(let media):
            VideoPlayback.play(media, from: self)
        case .image(let pictures):
            let viewer = UIHostingController(rootView: ImageViewer(pictures) { [weak self] in self?.dismiss(animated: true) })
            viewer.modalPresentationStyle = .fullScreen
            present(viewer, animated: true)
        case .link(let url):
            UIApplication.shared.open(url)
        case .article(let row, let url):
            interactions.markRead(row)
            openReader(.article(ArticleDestination(row: row, url: url)), from: row)
        case .reader(let destination): openReader(destination)
        case .translation(let row, let quote):
            timeline.switchTranslation(row, quote: quote)
        case .arrival(let row):
            let screen = ArrivalSheet(store: app.store, row: row) { [weak self] in self?.dismiss(animated: true) }
            let host = UIHostingController(rootView: screen)
            host.modalPresentationStyle = .pageSheet
            host.sheetPresentationController?.detents = [.medium(), .large()]
            present(host, animated: true)
        }
    }

    /// Opens the Reader on `destination`: in the Desk's pane while it shows
    /// one, else in a sheet, as on the iPhone.
    private func openReader(_ destination: ReaderDestination, from row: TimelineRow? = nil) {
        guard presentedViewController == nil else { return }
        if let desk, desk.showsPane {
            desk.show(destination, rowKey: row?.mergeKey)
            return
        }
        let screen = ReaderSheet(root: destination, interactions: interactions) { [weak self] in self?.dismiss(animated: true) }
        let host = UIHostingController(rootView: screen)
        host.modalPresentationStyle = .pageSheet
        present(host, animated: true)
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

    // MARK: - Item menu

    @objc private func pressed(_ gesture: UIGestureRecognizer) {
        guard gesture.state == .began || (gesture is UITapGestureRecognizer && gesture.state == .ended),
              presentedViewController == nil, let point = postPoint(gesture.location(in: collectionView)),
              let row = timeline.choose(at: point) else { return }
        menus?.showActions(for: row, at: gesture.location(in: view)) { [weak self] action in
            self?.perform(action, on: row)
        }
    }

    func performOnCurrentRow(_ action: ItemAction) {
        guard presentedViewController == nil, let row = timeline.currentRow else { return }
        guard action.applies(to: row) else {
            showNotice(ItemMenu.unavailable(action))
            return
        }
        perform(action, on: row)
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
            guard let hit = RowHit.opening(row) else { return }
            if presentedViewController != nil {
                dismiss(animated: false) { [weak self] in self?.perform(hit) }
            } else {
                perform(hit)
            }
        case .reveal(let key):
            // A sheet from before, or the folded pane slid out, would hide
            // the row.
            if desk?.arrangement == .folded, desk?.open != nil { desk?.close() }
            if presentedViewController != nil {
                dismiss(animated: false) { [weak self] in self?.timeline.reveal(key) }
            } else {
                timeline.reveal(key)
            }
        case .notice(let message):
            // Shown over the timeline, so a sheet from before closes first,
            // and the folded pane slides back.
            if desk?.arrangement == .folded, desk?.open != nil { desk?.close() }
            if presentedViewController != nil {
                dismiss(animated: false) { [weak self] in self?.showNotice(message) }
            } else {
                showNotice(message)
            }
        }
    }

    /// Asks about reporting the row's post or blocking its author.
    private func moderate(_ row: TimelineRow, _ request: @escaping (Item) -> ModerationRequest) {
        Task {
            guard let post = await interactions.moderatedPost(for: row) else {
                showNotice("This post is no longer on this device.")
                return
            }
            guard presentedViewController == nil else { return }
            let sheet = ModerationSheet(request: request(post), interactions: interactions) { [weak self] in self?.dismiss(animated: true) } done: { [weak self] in
                self?.showNotice($0)
            }
            let host = UIHostingController(rootView: sheet)
            host.modalPresentationStyle = .pageSheet
            present(host, animated: true)
        }
    }

    private func perform(_ action: ItemAction, on row: TimelineRow) {
        switch action {
        case .openOriginal:
            if let url = ItemMenu.originalURL(row) {
                if row.kind == .article { interactions.markRead(row) }
                UIApplication.shared.open(url)
            }
        case .openThread:
            openPost(row, withThread: true)
        case .openAuthor:
            if let url = RowText.profileURL(row) { UIApplication.shared.open(url) }
        case .bookmark:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            Task {
                if let message = await interactions.toggle(.bookmark, on: row) { showNotice(message) }
            }
        case .copyLink:
            guard let url = ItemMenu.originalURL(row) else { return }
            UIPasteboard.general.url = url
        case .copyText:
            Pasteboard.copy(ItemMenu.text(of: row))
        case .share:
            guard presentedViewController == nil, let url = ItemMenu.originalURL(row) else { return }
            let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            if let frame = timeline.visibleFrame(of: row) {
                sheet.popoverPresentationController?.sourceView = collectionView
                sheet.popoverPresentationController?.sourceRect = layout.centered(frame)
            }
            present(sheet, animated: true)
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
            guard presentedViewController == nil else { return }
            let screen = RowDetailsScreen(store: app.store, row: row) { [weak self] in self?.dismiss(animated: true) }
            let host = UIHostingController(rootView: screen)
            host.modalPresentationStyle = .pageSheet
            present(host, animated: true)
        }
    }

    private func setUpNotice() {
        notice.font = .preferredFont(forTextStyle: .footnote)
        notice.adjustsFontForContentSizeCategory = true
        notice.numberOfLines = 0
        notice.textAlignment = .center
        notice.textColor = Broadsheet.paper
        notice.backgroundColor = Broadsheet.ink
        notice.layer.cornerRadius = 12
        notice.layer.masksToBounds = true
        notice.isHidden = true
        notice.accessibilityIdentifier = "action-notice"
        notice.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(notice)
        NSLayoutConstraint.activate([
            notice.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            notice.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48),
            notice.bottomAnchor.constraint(equalTo: bottomButtons.topAnchor, constant: -12),
        ])
    }

    /// Shows `message` over the timeline for a few seconds; it never
    /// blocks the timeline.
    private func showNotice(_ message: String) {
        notice.text = "  \(message)  "
        notice.isHidden = false
        UIAccessibility.post(notification: .announcement, argument: message)
        noticeHide?.cancel()
        noticeHide = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.notice.isHidden = true
        }
    }

    // MARK: - Pull to refresh

    // The newest rows are at the bottom, so refreshing is a pull
    // up past the last row, where UIRefreshControl can't go. The sync mark
    // sits in the space below the last row, never over a row, and while a
    // refresh runs a bottom inset holds that space open, as
    // UIRefreshControl's does at the top. It draws itself in as the reader
    // pulls, circles while the refresh and sync run, and then rests.

    /// How far past the newest row a drag must end to refresh.
    private static let pullDistance: CGFloat = 72
    /// The space below the last row the mark sits in.
    private static let indicatorSpace: CGFloat = 56
    private static let markSize: CGFloat = 32

    private func setUpPullToRefresh() {
        // An empty or short timeline must still bounce to be pulled.
        collectionView.alwaysBounceVertical = true
        // VoiceOver can't pull past the end, so Refresh is also an action,
        // as are the Timeline menu's jumps for anyone without a keyboard.
        collectionView.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Refresh") { [weak self] _ in
                self?.refreshFromPull()
                return true
            },
            UIAccessibilityCustomAction(name: "Jump to Newest") { [weak self] _ in
                self?.timeline.jumpToNewest()
                return true
            },
            UIAccessibilityCustomAction(name: "Jump to Marker") { [weak self] _ in
                self?.timeline.jumpToMarker()
                return true
            },
            UIAccessibilityCustomAction(name: "Back to Where You Scrolled To") { [weak self] _ in
                guard let self, !self.scrollBackButton.isHidden else { return false }
                self.timeline.jumpToScrollBack()
                return true
            },
            UIAccessibilityCustomAction(name: "Jump Back") { [weak self] _ in
                guard let self, self.timeline.canJumpBack else { return false }
                self.timeline.jumpBack()
                return true
            },
        ]
    }

    /// How far the reader has dragged past the newest row.
    private var pastNewestEdge: CGFloat {
        let insets = collectionView.adjustedContentInset
        // A timeline shorter than the screen ends where the screen does.
        let end = max(collectionView.contentSize.height + insets.bottom, collectionView.bounds.height - insets.top)
        return collectionView.contentOffset.y + collectionView.bounds.height - end
    }

    /// The mark, made the first time it's needed: most launches never pull.
    private func makePullMark() -> PullRingView {
        if let pullMarkView { return pullMarkView }
        let host = UIHostingController(rootView: PullRefreshMark(state: pullRefresh))
        host.sizingOptions = []
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        addChild(host)
        let mark = PullRingView(size: Self.markSize, refreshView: host.view)
        mark.accessibilityIdentifier = "refresh-indicator"
        // In the collection view, so it scrolls with the rows it sits below.
        collectionView.addSubview(mark)
        host.didMove(toParent: self)
        pullMarkView = mark
        placeRefreshIndicator()
        return mark
    }

    /// Centres the mark in the space just below the last row.
    private func placeRefreshIndicator() {
        guard collectionView != nil, let pullMarkView else { return }
        let center = CGPoint(x: collectionView.bounds.midX, y: collectionView.contentSize.height + Self.indicatorSpace / 2)
        if pullMarkView.center != center { pullMarkView.center = center }
    }

    /// Fills the ring as the reader pulls, whole (and in ink) once letting
    /// go would refresh.
    private func showPullProgress() {
        guard !isPullRefreshing else { return }
        let past = collectionView.isTracking ? pastNewestEdge : 0
        let pull = min(1, max(0, past / Self.pullDistance))
        guard pull > 0 || pullMarkView != nil else { return }
        let mark = makePullMark()
        // Visible as soon as the pull starts; the drawing shows how far.
        let alpha: CGFloat = pull > 0 ? 1 : 0
        if alpha != mark.alpha { mark.alpha = alpha }
        mark.setPull(pull)
    }

    private func refreshFromPull() {
        guard !isPullRefreshing else { return }
        isPullRefreshing = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let mark = makePullMark()
        mark.alpha = 1
        mark.setPull(1)
        pullRefresh.phase = .syncing
        mark.showsRefresh = true
        collectionView.contentInset.bottom += Self.indicatorSpace
        let sync = app.sync
        // A pull syncs too, so the ring shows iCloud as well as the feeds.
        sync?.tapped()
        Task { [weak self, app] in
            let began = ContinuousClock.now
            // Chasing until the refresh and the sync end, for a little while
            // at most: new posts land as they come, and one slow feed can
            // keep the refresh going long after. It goes on without the ring.
            let finished = await PullToRefresh.finishes(since: began, refresh: { await app.refreshNow() }, isSyncing: { @MainActor in
                sync?.status.isCatchingUp == true
            })
            // At least one turn of the chase, so a quick refresh isn't a flicker.
            let shown = ContinuousClock.now - began
            if shown < .milliseconds(1_200) { try? await Task.sleep(for: .milliseconds(1_200) - shown) }
            guard let self else { return }
            // A refresh or a sync still going after the wait isn't shown as
            // done: the space closes on the chasing arcs, and the bar's mark
            // goes on for the sync.
            if finished, sync?.status.isCatchingUp != true {
                let failed: Bool
                if case .failed? = sync?.status.phase { failed = true } else { failed = false }
                let end: RingMark.Phase = failed ? .failed : .synced
                pullRefresh.phase = end
                // The ring settles, and stays a moment before the space closes.
                let settle = RingMark.settleTime(end, reduceMotion: UIAccessibility.isReduceMotionEnabled) ?? 1
                try? await Task.sleep(for: .seconds(settle + (failed ? 1.2 : 0.4)))
            }
            isPullRefreshing = false
            UIView.animate(withDuration: 0.2) {
                mark.alpha = 0
                self.collectionView.contentInset.bottom -= Self.indicatorSpace
                // A reader still in the space comes back to the last row.
                // Mid-fling the scroll view settles itself, and setting the
                // offset would stop the fling.
                guard !self.isScrolling else { return }
                let insets = self.collectionView.adjustedContentInset
                let maxOffset = max(-insets.top, self.collectionView.contentSize.height - self.collectionView.bounds.height + insets.bottom)
                if self.collectionView.contentOffset.y > maxOffset {
                    self.collectionView.contentOffset.y = maxOffset
                }
            } completion: { _ in
                // Ready to draw in again on the next pull, unless one began.
                guard !self.isPullRefreshing else { return }
                self.pullRefresh.phase = nil
                mark.showsRefresh = false
            }
        }
    }

    // MARK: - Unread pill

    private func setUpUnreadPill() {
        var configuration = UIButton.Configuration.filled()
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = Broadsheet.ink
        configuration.baseForegroundColor = Broadsheet.paper
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16)
        unreadPill.configuration = configuration
        unreadPill.isHidden = true
        unreadPill.accessibilityIdentifier = "unread-pill"
        unreadPill.accessibilityHint = "Jumps to the newest posts."
        unreadPill.addAction(UIAction { [weak self] _ in self?.timeline.jumpToNewest() }, for: .primaryActionTriggered)
        // Placed with the scroll-back button (`setUpScrollBackButton`).
    }

    // MARK: - Scroll-back button

    /// Beside the unread pill in views, on its own in sources.
    private func setUpScrollBackButton() {
        var configuration = UIButton.Configuration.filled()
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = Broadsheet.ink
        configuration.baseForegroundColor = Broadsheet.paper
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 16)
        configuration.image = UIImage(systemName: ScrollBackButton.symbol)
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
        configuration.imagePadding = 6
        configuration.titleLineBreakMode = .byTruncatingTail
        scrollBackButton.configuration = configuration
        scrollBackButton.isHidden = true
        scrollBackButton.accessibilityIdentifier = ScrollBackButton.identifier
        scrollBackButton.accessibilityHint = ScrollBackButton.hint
        scrollBackButton.addAction(UIAction { [weak self] _ in self?.timeline.jumpToScrollBack() }, for: .primaryActionTriggered)
        // Its time shortens only when even a line of its own is too narrow.
        scrollBackButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // Side by side, the button left of the pill, the two centred
        // together; at the accessibility text sizes, where the time and
        // the count don't fit on one line, the button goes above the pill.
        bottomButtons.addArrangedSubview(scrollBackButton)
        bottomButtons.addArrangedSubview(unreadPill)
        bottomButtons.spacing = 8
        bottomButtons.alignment = .center
        bottomButtons.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bottomButtons)
        NSLayoutConstraint.activate([
            bottomButtons.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            bottomButtons.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            bottomButtons.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, constant: -24),
        ])
        arrangeBottomButtons()
    }

    private func arrangeBottomButtons() {
        bottomButtons.axis = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? .vertical : .horizontal
    }

    // MARK: - Scroll diagnostics

    private func setUpDiagnostics() {
        let hud = UILabel()
        hud.numberOfLines = 0
        hud.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        hud.textColor = .white
        hud.backgroundColor = UIColor.black.withAlphaComponent(0.72)
        hud.layer.cornerRadius = 8
        hud.layer.masksToBounds = true
        hud.isUserInteractionEnabled = true
        hud.accessibilityIdentifier = "hitch-hud"
        hud.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(resetDiagnostics)))
        hud.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hud)
        self.hud = hud
        var constraints = [
            hud.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            // Top left, clear of the Sources button at the top right.
            hud.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
        ]

        if let addSampleRows = app.addSampleRows {
            var configuration = UIButton.Configuration.filled()
            configuration.title = "+20"
            configuration.cornerStyle = .capsule
            configuration.baseBackgroundColor = UIColor.black.withAlphaComponent(0.72)
            let add = UIButton(configuration: configuration)
            add.accessibilityIdentifier = "add-newer"
            add.addAction(UIAction { _ in Task { await addSampleRows() } }, for: .primaryActionTriggered)
            add.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(add)
            constraints += [
                add.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
                add.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            ]
        }
        NSLayoutConstraint.activate(constraints)

        let monitor = HitchMonitor { [weak self] text in self?.hud?.text = text }
        timeline.monitor = monitor
        monitor.start()
    }

    @objc private func resetDiagnostics() {
        timeline.resetDiagnostics()
    }
}

/// The timeline's collection view. It notes when an assistive technology
/// or a hardware keyboard scrolls it, since those scrolls are the reader's
/// but involve no touch.
final class TimelineCollectionView: UICollectionView {
    var onReaderInput: (() -> Void)?
    private var readerInputUntil = ContinuousClock.now

    var handledReaderInputRecently: Bool { ContinuousClock.now < readerInputUntil }

    /// Long enough for the animated page scroll that follows.
    private func noteReaderInput() {
        onReaderInput?()
        readerInputUntil = .now + .milliseconds(700)
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        // Not under the "Syncing in Progress" screen.
        guard !SyncingGate.holdsTimeline else { return false }
        noteReaderInput()
        return super.accessibilityScroll(direction)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if presses.contains(where: { $0.key.map { Self.scrollingKeys.contains($0.keyCode) } ?? false }) {
            guard !SyncingGate.holdsTimeline else { return }
            noteReaderInput()
        }
        super.pressesBegan(presses, with: event)
    }

    private static let scrollingKeys: Set<UIKeyboardHIDUsage> = [
        .keyboardUpArrow, .keyboardDownArrow, .keyboardPageUp, .keyboardPageDown,
        .keyboardHome, .keyboardEnd, .keyboardSpacebar,
    ]
}


/// The Desk's spine (ADR 0059): a dark
/// bar level with the row open in the pane.
final class SpineView: UIView {
    private let bar = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        isUserInteractionEnabled = false
        accessibilityIdentifier = "desk-spine"
        bar.backgroundColor = Broadsheet.ink
        bar.layer.cornerRadius = 2.5
        bar.isHidden = true
        bar.accessibilityIdentifier = "desk-spine-bar"
        addSubview(bar)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Puts the bar level with `row`, in this view's coordinates; nil
    /// hides it.
    func mark(_ row: CGRect?) {
        guard let row else {
            bar.isHidden = true
            return
        }
        bar.frame = CGRect(x: 0, y: row.minY, width: bounds.width, height: row.height)
        bar.isHidden = false
    }
}
