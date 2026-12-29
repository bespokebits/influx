// A post's thread: the posts it answers above it, then the post, then the
// replies, indented by depth. Opened from the "Replying to" chip or by
// tapping a post; it is fetched when it opens and never stored. A post with
// no thread to open shows on its own, from the store, the same way. It is an
// ordinary SwiftUI list: threads are short, so the timeline's bitmap rows
// aren't needed here.
import SwiftUI
#if os(iOS)
import UIKit
#endif
import InfluxKit

enum ReaderDestination: Hashable {
    case article(ArticleDestination)
    case quote(Item.Quote)
    /// `boost` is the timeline row's boost line, for the opened post.
    case thread(Item, boost: String? = nil)
    /// A post with no thread to open, on its own.
    case post(Item, boost: String? = nil)

    /// The page's name, as its navigation title says it. The Mac's Reader
    /// panel shows it in its own header, since it has no navigation bar.
    var title: String {
        switch self {
        case .article(let article): article.source
        case .quote: "Quoted post"
        case .thread: "Thread"
        case .post: "Post"
        }
    }

    /// Which page this is, apart from anything in it that can change: a
    /// post fetched again after a like or a refresh is the same page.
    var identity: String {
        switch self {
        case .article(let article): "article:\(article.itemID.map(String.init) ?? "-"):\(article.url?.absoluteString ?? "")"
        case .quote(let quote): "quote:\(quote.mergeKey)"
        case .thread(let post, _): "thread:\(post.mergeKey)"
        case .post(let post, _): "post:\(post.mergeKey)"
        }
    }
}

/// The Reader on iOS: a sheet with its own navigation bar. The Mac shows
/// the same pages in a panel over the timeline (`ReaderPanel`).
struct ReaderSheet: View {
    let root: ReaderDestination
    let interactions: RowInteractions
    var close: () -> Void

    var body: some View {
        NavigationStack {
            ReaderPage(destination: root, interactions: interactions)
                .navigationDestination(for: ReaderDestination.self) {
                    ReaderPage(destination: $0, interactions: interactions).flatBackButton()
                }
                .paperBar()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: close)
                            .buttonStyle(BarButtonStyle(confirms: true))
                            .accessibilityIdentifier("thread-done")
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
        }
        .presentationBackground(Color.paint(Broadsheet.paper))
        .sheetMenus()
        // A video played from the thread stops with it.
        .onDisappear { VideoPlayback.stop() }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 680, minHeight: 520, idealHeight: 720)
        #endif
    }
}

extension EnvironmentValues {
    /// Opens a page on top, where the Reader keeps its own pages (the Mac's
    /// pane). Nil in a navigation stack, which opens them itself.
    @Entry var openReaderPage: (@MainActor (ReaderDestination) -> Void)?
    /// False on a page of the Mac's pane while another lies on top of it.
    /// Such a page stays mounted, so coming back to it is no `onAppear`.
    @Entry var isTopReaderPage = true
}

/// A link to another page of the Reader, drawn as its label alone.
struct ReaderLink<Label: View>: View {
    let destination: ReaderDestination
    let label: Label
    @Environment(\.openReaderPage) private var openPage

    init(to destination: ReaderDestination, @ViewBuilder label: () -> Label) {
        self.destination = destination
        self.label = label()
    }

    var body: some View {
        Group {
            if let openPage {
                Button { openPage(destination) } label: { label }
            } else {
                NavigationLink(value: destination) { label }
            }
        }
        .buttonStyle(.plain)
    }
}

/// One page of the Reader, wherever it is shown.
struct ReaderPage: View {
    let destination: ReaderDestination
    let interactions: RowInteractions

    var body: some View {
        switch destination {
        case .article(let article): ArticlePage(page: article, library: interactions.articles, interactions: interactions)
        case .thread(let post, let boost): ThreadPage(post: post, interactions: interactions, boost: boost)
        case .post(let post, let boost): ThreadPage(post: post, interactions: interactions, alone: true, boost: boost)
        case .quote(let quote):
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(quote.authorName).font(.headline)
                            Text(quote.authorHandle).font(.caption)
                        }
                        Spacer()
                        QuoteMenu(quote: quote, interactions: interactions)
                    }
                    ReaderTranslation(input: TranslatedText(body: quote.body)) { shown, language in
                        Text.spoken(shown.body, language: language).font(.system(.title3, design: .serif)).textSelection(.enabled)
                    }
                    if let image = quote.image { RemoteImage(media: image).keepingPictureSize(image) }
                    if let address = quote.url, let url = URL(string: address), ["https", "http"].contains(url.scheme?.lowercased()) {
                        Divider()
                        ReaderExternalLinks(url: url)
                    }
                }
                .frame(maxWidth: 620, alignment: .leading)
                .padding(20).frame(maxWidth: .infinity)
            }
            .background(Color.paint(Broadsheet.paper))
            .foregroundStyle(Color.paint(Broadsheet.ink)).tint(Color.paint(Broadsheet.ink))
            .navigationTitle("Quoted post")
        }
    }
}

/// One thread, for the post it was opened on. Tapping another post in it
/// opens that post's thread on top.
private struct ThreadPage: View {
    let post: Item
    let interactions: RowInteractions
    /// The post has no thread to fetch: it shows on its own.
    var alone = false
    /// The boost line of the row it was opened from, shown above the post.
    var boost: String? = nil
    @State private var thread: PostThread?
    @State private var failure: String?
    /// The latest state of each post the reader acted on here.
    @State private var viewers: [String: Item.Viewer] = [:]
    /// The posts whose only action is Influx's own bookmark, by merge key:
    /// a rich feed's posts that the store holds (ADR 0031). A rich post
    /// only seen here has no action at all.
    @State private var ownBookmarks: Set<String> = []
    @State private var notice: String?
    @State private var replyTarget: Item?
    @State private var moderating: ModerationRequest?
    #if os(iOS)
    @State private var shownPictures: PostPictures?
    #else
    @State private var picturePresenter = NSViewController()
    #endif
    @Environment(\.isTopReaderPage) private var isTopPage

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let thread {
                        // Missing posts are noted at the edge of their list,
                        // since a gap doesn't say where in it they fall.
                        if let note = thread.missingNote(at: .ancestors) { ThreadMissingNoteView(note: note, wholeThread: thread.wholeThread) }
                        ForEach(thread.ancestors, id: \.remoteID) { entry(for: $0, depth: 0, isFocus: false) }
                        entry(for: thread.post, depth: 0, isFocus: true, article: thread.article).id("focus")
                        ForEach(thread.replies, id: \.item.remoteID) { entry(for: $0.item, depth: $0.depth, isFocus: false) }
                        if let note = thread.missingNote(at: .replies) { ThreadMissingNoteView(note: note, wholeThread: thread.wholeThread) }
                    } else {
                        entry(for: post, depth: 0, isFocus: true).id("focus")
                        if alone {
                            EmptyView()
                        } else if let failure {
                            Text(failure)
                                .font(.callout)
                                .foregroundStyle(Color.paint(Broadsheet.ink2))
                                .padding(20)
                                .accessibilityIdentifier("thread-error")
                        } else {
                            ProgressView().frame(maxWidth: .infinity).padding(24)
                        }
                    }
                    if let address = post.url, let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased()) {
                        ReaderExternalLinks(url: url, app: .forPost(sourceID: post.sourceID))
                            .font(.callout).padding(20)
                    }
                }
            }
            .onChange(of: thread?.ancestors.count) { scroller.scrollTo("focus", anchor: .top) }
        }
        .background(Color.paint(Broadsheet.paper))
        .navigationTitle(alone ? "Post" : "Thread")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .overlay(alignment: .bottom) {
            if let notice {
                Text(notice)
                    .font(.footnote)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule(style: .circular).fill(Color.paint(Broadsheet.wash)))
                    .overlay(Capsule(style: .circular).strokeBorder(Color.paint(Broadsheet.rule)))
                    .padding(.bottom, 16)
                    .task(id: notice) {
                        try? await Task.sleep(for: .seconds(3))
                        self.notice = nil
                    }
            }
        }
        .accessibilityIdentifier("thread")
        .task { await load() }
        .sheet(isPresented: Binding(get: { replyTarget != nil }, set: { if !$0 { replyTarget = nil } })) {
            if let replyTarget {
                ReplySheet(post: replyTarget, interactions: interactions) {
                    notice = "Reply sent."
                    Task { await load(refresh: true) }
                }
            }
        }
        .sheet(item: $moderating) { request in
            ModerationSheet(request: request, interactions: interactions) { moderating = nil } done: { hidAuthor($0) }
        }
        // Back from a deeper thread page, where the reader may have acted
        // on the same posts: show them as they now stand.
        .onAppear { refreshActions() }
        .onChange(of: isTopPage) { if isTopPage { refreshActions() } }
        #if os(iOS)
        .fullScreenCover(item: $shownPictures) { shown in ImageViewer(shown) { shownPictures = nil } }
        #else
        .background(PicturePresenter(controller: picturePresenter))
        #endif
    }

    /// `article` is the post's long-form article, which its link card
    /// opens (ADR 0031): only the thread's own post has one.
    private func entry(for item: Item, depth: Int, isFocus: Bool, article: ReaderArticle? = nil) -> some View {
        var shown = item
        if let viewer = viewers[item.mergeKey] { shown.viewer = viewer }
        let ownBookmark = ownBookmarks.contains(item.mergeKey)
        // A post opens its own thread only where it has one: on a rich
        // feed, the context around the post names none.
        let opensThread = interactions.connector(forSource: item.sourceID)?.offersThread(of: ItemReference(item)) ?? false
        // The opened post keeps the boost that put its row in the feed: a
        // fetched thread holds only the original post.
        return ThreadPostView(item: shown, store: interactions.translationStore, depth: depth, isFocus: isFocus, boost: isFocus ? boost : nil,
                              longform: article.map { ArticleDestination.Longform.article($0) },
                              opensThread: opensThread,
                              actions: ownBookmark ? [.bookmark] : [.boost, .like, .bookmark],
                              reply: interactions.replyConnector(for: item) == nil ? nil : { replyTarget = item },
                              moderate: { moderate(item, $0) }, open: { open(item, at: $0) }) { toggle in
            // Shows the change at once, as the timeline does.
            let viewer = shown.viewer ?? Item.Viewer()
            if viewer.unconfirmed != true { viewers[shown.mergeKey] = viewer.applying(viewer.action(toggle)) }
            Task {
                notice = await interactions.toggle(toggle, on: shown) { viewers[shown.mergeKey] = $0 }
                // Another toggle of this post may have finished, or gone
                // back, meanwhile; show the post as it now stands.
                let viewer: Item.Viewer?
                if ownBookmark {
                    viewer = await interactions.ownBookmark(of: shown)
                } else {
                    viewer = try? await interactions.actions.viewer(of: shown)
                }
                if let viewer { viewers[shown.mergeKey] = viewer }
            }
        }
    }

    private func moderate(_ item: Item, _ action: ItemAction) {
        switch action {
        case .report: moderating = .report(item)
        case .block: moderating = .block(item)
        case .mute: Task { hidAuthor(await interactions.mute(authorOf: item)) }
        default: break
        }
    }

    /// Says what came of it, and takes a hidden author's posts out of the
    /// thread as it stands.
    private func hidAuthor(_ message: String) {
        notice = message
        guard let shown = thread else { return }
        Task { thread = await interactions.hidingAuthors(in: shown) }
    }

    /// A video or gif plays as it does from the timeline; an image opens
    /// as large as fits, with the post's others beside it.
    private func open(_ item: Item, at index: Int) {
        let media = item.media[index]
        if VideoPlayback.canPlay(media) {
            #if os(iOS)
            VideoPlayback.play(media, from: Self.topViewController())
            #else
            VideoPlayback.play(media, from: nil)
            #endif
        } else {
            guard let pictures = PostPictures(in: item.media, openedAt: index) else { return }
            #if os(iOS)
            shownPictures = pictures
            #else
            if let window = picturePresenter.view.window {
                picturePresenter.presentAsSheet(PictureSheet(pictures, in: window))
            }
            #endif
        }
    }

    #if os(iOS)
    /// What the player goes over: the thread sheet itself.
    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var top = scene?.keyWindow?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
    #endif

    private func refreshActions() {
        guard let thread else { return }
        let posts = thread.ancestors + [thread.post] + thread.replies.map(\.item)
        Task {
            await findOwnBookmarks(of: posts)
            // A post no action applies to (a rich post) stays without.
            for item in posts where item.viewer != nil && !ownBookmarks.contains(item.mergeKey) {
                if let viewer = try? await interactions.actions.viewer(of: item) { viewers[item.mergeKey] = viewer }
            }
        }
    }

    /// Finds which of `posts` have Influx's own bookmark, with its state. A
    /// post that came with its service's viewer state never has one, so the
    /// store isn't asked about it.
    private func findOwnBookmarks(of posts: [Item]) async {
        for item in posts where item.viewer == nil {
            guard let viewer = await interactions.ownBookmark(of: item) else { continue }
            ownBookmarks.insert(item.mergeKey)
            viewers[item.mergeKey] = viewer
        }
    }

    private func load(refresh: Bool = false) async {
        await findOwnBookmarks(of: [post])
        guard !alone else { return }
        guard thread == nil || refresh, let connector = interactions.connector(forSource: post.sourceID) else {
            if thread == nil { failure = "Sign in to this account on this device to see the thread." }
            return
        }
        do {
            var loaded = try await interactions.actions.thread(of: post, with: connector)
            await findOwnBookmarks(of: loaded.ancestors + [loaded.post] + loaded.replies.map(\.item))
            // The row it was opened from may be covered for another copy's mark.
            loaded.post.cover(with: post.contentWarning)
            thread = await interactions.hidingAuthors(in: loaded)
            failure = nil
        } catch {
            failure = switch error {
            case ConnectorError.offline: "Couldn't load the thread: no connection."
            case ConnectorError.notFound: "This post is gone."
            case ConnectorError.unauthorized: "Couldn't load the thread: sign in to this account again."
            default: "Couldn't load the thread."
            }
        }
    }
}

/// One post in a thread, Broadsheet style: author line, serif text with its
/// links, media, and its actions: the three post actions, or only the
/// bookmark for a post whose bookmark Influx keeps.
private struct ThreadPostView: View {
    let item: Item
    let store: InfluxStore
    let depth: Int
    let isFocus: Bool
    /// "Boosted by …" above the opened post, when a boost put it in the feed.
    var boost: String? = nil
    /// What its link card opens in place of the page, for a rich post
    /// that is a long-form article.
    var longform: ArticleDestination.Longform? = nil
    /// Whether tapping the post opens its own thread on top.
    let opensThread: Bool
    /// The icons under the post, shown when it has viewer state.
    let actions: [RowAction]
    let reply: (() -> Void)?
    /// Reports the post, or mutes or blocks its author.
    let moderate: (ItemAction) -> Void
    /// Opens what is at a place in the post's media.
    let open: (Int) -> Void
    let toggle: (Item.Viewer.Toggle) -> Void
    /// Set once the reader asks to see a post that is covered.
    @State private var uncovered = false

    /// Replies nest, but never so deep the text gets too narrow to read.
    private var indent: CGFloat { CGFloat(min(depth, 4)) * 16 }

    /// The warning the post is still behind.
    private var cover: Item.ContentWarning? { uncovered ? nil : item.contentWarning }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if cover?.coversText == true {
                heading
            } else {
                ReaderTranslation(input: TranslatedText(body: item.body, links: item.links), owner: item, store: store) { shown, language in
                    if isFocus || !opensThread {
                        postText(shown, language: language)
                    } else {
                        ReaderLink(to: .thread(item)) { postText(shown, language: language) }
                    }
                }
            }
            if let cover {
                PostCover(warning: cover) { uncovered = true }
            } else {
                attachments
            }
            HStack(spacing: 28) {
                if let viewer = item.viewer {
                    if let reply {
                        Button(action: reply) { Image(systemName: "arrowshape.turn.up.left").frame(minWidth: 32, minHeight: 32) }
                            .buttonStyle(.plain).accessibilityLabel("Reply")
                    }
                    ForEach(actions, id: \.self) { action in
                        let (name, on) = RowText.symbol(action, viewer)
                        Button {
                            if let toggle = action.toggle { self.toggle(toggle) }
                        } label: {
                            Image(systemName: name)
                                .foregroundStyle(Color.paint(on ? (action == .like ? Broadsheet.liked : action == .boost ? Broadsheet.boosted : Broadsheet.ink) : Broadsheet.ink2))
                                .frame(minWidth: 32, minHeight: 32, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(RowText.actionName(action, viewer))
                    }
                }
                PostMenu(post: item, choose: moderate)
            }
            .padding(.top, 2)
        }
        .padding(.leading, 20 + indent)
        .padding(.trailing, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isFocus ? Color.paint(Broadsheet.wash).opacity(0.5) : .clear)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.paint(Broadsheet.rule)).frame(height: 1).padding(.horizontal, 20)
        }
        .overlay(alignment: .leading) {
            if depth > 0 {
                Rectangle().fill(Color.paint(Broadsheet.rule)).frame(width: 1).padding(.leading, 12 + indent - 8)
            }
        }
    }

    /// The post's link card, pictures and quote.
    @ViewBuilder private var attachments: some View {
        Group {
            if let card = item.linkCard, let url = URL(string: card.url), ["https", "http"].contains(url.scheme?.lowercased()) {
                ReaderLink(to: .article(ArticleDestination(card: card, url: url, longform: longform))) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.site.uppercased()).font(.caption2).foregroundStyle(Color.paint(Broadsheet.ink2))
                        Text("\(card.title) ›")
                            .font(.system(.subheadline, design: .serif))
                            .foregroundStyle(Color.paint(Broadsheet.ink))
                            .accessibilityLabel(card.title)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.paint(Broadsheet.wash))
                }
            }
            ForEach(Array(item.media.prefix(4).enumerated()), id: \.offset) { index, media in
                Button { open(index) } label: { RemoteImage(media: media, label: RowText.playLabel(media)) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("thread-media")
                    .keepingPictureSize(media)
            }
            if let quote = item.quote {
                ThreadQuoteCard(quote: quote, owner: item, store: store).padding(.top, 4)
            }
        }
    }

    /// Who boosted it, who wrote it and when.
    private var heading: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let boost {
                Text(boost)
                    .font(.caption)
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
                    .accessibilityLabel(boost.replacingOccurrences(of: " · 🚀 ", with: ", boosted "))
                    .accessibilityIdentifier("reader-boost")
            }
            HStack(spacing: 6) {
                Text(item.authorName).fontWeight(.medium).foregroundStyle(Color.paint(Broadsheet.ink))
                Text("\(item.authorHandle) · \(item.publishedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute()))")
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
                    .lineLimit(1)
            }
            .font(.caption)
        }
    }

    private func postText(_ shown: TranslatedText, language: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            heading
            Text(Self.attributedBody(shown, language: language))
                .font(.system(isFocus ? .title3 : .body, design: .serif))
                .foregroundStyle(Color.paint(Broadsheet.ink))
                .tint(Color.paint(Broadsheet.ink))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The body with its links made tappable.
    static func attributedBody(_ item: TranslatedText, language: String?) -> AttributedString {
        let string = NSMutableAttributedString(string: item.body)
        for link in item.links {
            guard link.start >= 0, link.start + link.length <= string.length, let url = URL(string: link.url) else { continue }
            string.addAttribute(.link, value: url, range: NSRange(location: link.start, length: link.length))
        }
        var result = AttributedString(string)
        result.languageIdentifier = language
        return result
    }
}

/// The boost line the Reader shows above a boosted post. It comes from the
/// timeline row, not the opened item: a row joins every copy of its post and
/// names the boosters of all of them, while the Reader opens one copy. It
/// says what the row says: who boosted it (`RowText.contextLine`) and, for a
/// boost at least a minute after the post, when (`RowText.boostDate`).
enum ReaderBoost {
    static func line(for row: TimelineRow) -> String? {
        guard !row.boostedBy.isEmpty, let boosters = RowText.contextLine(row) else { return nil }
        guard let boosted = RowText.boostDate(row) else { return boosters }
        return "\(boosters) · 🚀 \(boosted.formatted(.dateTime.month(.abbreviated).day().hour().minute()))"
    }
}

/// What a thread says where posts are missing from it: a note on the wash
/// colour with a heading, a sentence per reason, and a way to the whole
/// thread on its own site (#234).
struct ThreadMissingNoteView: View {
    let note: PostThread.MissingNote
    let wholeThread: (url: URL, site: String)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(note.heading)
                .textCase(.uppercase)
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.paint(Broadsheet.ink2))
                .accessibilityAddTraits(.isHeader)
            ForEach(note.sentences, id: \.self) { sentence in
                Text(sentence)
                    .font(.system(.subheadline, design: .serif))
                    .foregroundStyle(Color.paint(Broadsheet.ink))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let wholeThread {
                Link(destination: wholeThread.url) {
                    Text("Read the whole thread on \(wholeThread.site) \(Image(systemName: "arrow.up.right"))")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.paint(Broadsheet.ink))
                        .underline()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Read the whole thread on \(wholeThread.site)")
                .accessibilityIdentifier("thread-whole-\(note.position.rawValue)")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.paint(Broadsheet.wash))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("thread-missing-\(note.position.rawValue)")
    }
}

/// A quoted post in a thread, as the timeline's quote card draws it: a
/// hairline box with its picture, "name  @handle", its text and its site,
/// opening the quoted post. An unavailable quote keeps the box and says so
/// in one italic line over its site, each line cut short.
struct ThreadQuoteCard: View {
    let quote: Item.Quote
    var owner: Item?
    var store: InfluxStore?

    var body: some View {
        if !quote.isUnavailable, TranslationPreferences.current != nil {
            VStack(alignment: .leading, spacing: 0) {
                if let image = quote.image {
                    ReaderLink(to: .quote(quote)) {
                        RemoteImage(media: image, maxHeight: 280).keepingPictureSize(image, maxHeight: 280)
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    ReaderTranslation(input: TranslatedText(body: quote.body), owner: owner, store: store, quote: true) { shown, language in
                        ReaderLink(to: .quote(quote)) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(Text(quote.authorName).foregroundStyle(Color.paint(Broadsheet.ink)))  \(Text(quote.authorHandle).foregroundStyle(Color.paint(Broadsheet.ink2)))")
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                let body = shown.body.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !body.isEmpty {
                                    Text.spoken(body, language: language)
                                        .font(.system(.subheadline, design: .serif))
                                        .foregroundStyle(Color.paint(Broadsheet.ink))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .multilineTextAlignment(.leading)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("thread-quote")
                    }
                    if let site = RowText.site(of: quote) {
                        ReaderLink(to: .quote(quote)) {
                            Text(site).font(.caption).foregroundStyle(Color.paint(Broadsheet.ink2)).lineLimit(1)
                        }
                    }
                }
                .padding(10)
            }
            .frame(maxWidth: RowLayout.mediaMaxWidth, alignment: .leading)
            .overlay { Rectangle().strokeBorder(Color.paint(Broadsheet.rule), lineWidth: 1) }
        } else if !quote.isUnavailable {
            ReaderLink(to: .quote(quote)) { card }
        } else if let url = quote.url.flatMap({ URL(string: $0) }) {
            Link(destination: url) { card }
                .buttonStyle(.plain)
        } else {
            card
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !quote.isUnavailable, let image = quote.image {
                RemoteImage(media: image, maxHeight: 280).keepingPictureSize(image, maxHeight: 280)
            }
            VStack(alignment: .leading, spacing: 4) {
                if quote.isUnavailable {
                    Text(RowText.quoteUnavailableText)
                        .font(.system(.subheadline, design: .serif).italic())
                        .foregroundStyle(Color.paint(Broadsheet.ink2))
                        .lineLimit(1)
                } else {
                    Text("\(Text(quote.authorName).foregroundStyle(Color.paint(Broadsheet.ink)))  \(Text(quote.authorHandle).foregroundStyle(Color.paint(Broadsheet.ink2)))")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    let body = quote.body.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !body.isEmpty {
                        Text(body)
                            .font(.system(.subheadline, design: .serif))
                            .foregroundStyle(Color.paint(Broadsheet.ink))
                            .lineLimit(Int(RowLayout.quoteBodyLines))
                            .multilineTextAlignment(.leading)
                    }
                }
                if let site = RowText.site(of: quote) {
                    Text(site).font(.caption).foregroundStyle(Color.paint(Broadsheet.ink2)).lineLimit(1)
                }
            }
            .padding(10)
        }
        .frame(maxWidth: RowLayout.mediaMaxWidth, alignment: .leading)
        .overlay { Rectangle().strokeBorder(Color.paint(Broadsheet.rule), lineWidth: 1) }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(quote.isUnavailable ? RowText.quoteUnavailableLabel(quote) : Self.label(quote))
        .accessibilityIdentifier(quote.isUnavailable ? "thread-quote-unavailable" : "thread-quote")
    }

    private static func label(_ quote: Item.Quote) -> String {
        let body = quote.body.trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? "Quoting \(quote.authorName)" : "Quoting \(quote.authorName): \(body)"
    }
}

extension View {
    /// Keeps a `RemoteImage` of `media` at the left of its column, as the
    /// timeline does (an article's page centres it), and no wider than its
    /// picture: a small one isn't blown up, and beside a narrow one nothing
    /// answers a tap.
    func keepingPictureSize(_ media: Item.Media, maxHeight: CGFloat = 420, alignment: Alignment = .leading) -> some View {
        frame(maxWidth: MediaGrid.widest(media, maxHeight: maxHeight, enlarging: MediaGrid.enlarging(media)))
            .frame(maxWidth: .infinity, alignment: alignment)
    }
}

/// An image or a video's still, loaded at the size it is shown through the
/// pinned media loader, with its box sized before it loads. In `.fill`
/// mode it fills its box (a thread's tiles); in `.fit` mode the whole
/// image shows, as large as fits (the image viewer).
struct RemoteImage: View {
    let media: Item.Media
    var maxHeight: CGFloat = 420
    var contentMode: ContentMode = .fill
    /// The longest side to decode at; by default enough for `maxHeight`.
    var pixels: Int?
    /// What VoiceOver reads in place of what the picture is, where a tap
    /// does something with it.
    var label: String?
    @State private var image: CGImage?
    @Environment(\.displayScale) private var scale

    init(media: Item.Media, maxHeight: CGFloat = 420, contentMode: ContentMode = .fill, pixels: Int? = nil, label: String? = nil) {
        self.media = media
        self.maxHeight = maxHeight
        self.contentMode = contentMode
        self.pixels = pixels
        self.label = label
        // An image that is ready at a known size shows at once.
        if let pixels, media.kind == .image {
            _image = State(initialValue: MediaImages.shared.image(for: MediaRequest(url: media.url, pixels: pixels)))
        }
    }

    var body: some View {
        // In the viewer the decoded picture can be wider than the post's
        // placeholder. Use the whole available width in that case.
        let aspect: CGFloat = if maxHeight == .infinity, let image {
            CGFloat(image.width) / CGFloat(image.height)
        } else {
            CGFloat(media.aspect)
        }
        // The overlays sit on the aspect-shaped box, before it is framed,
        // so the image is cut to the image's own shape and never to the
        // wider frame around it.
        Color.paint(Broadsheet.wash)
            .aspectRatio(aspect, contentMode: .fit)
            .overlay {
                if let image {
                    Image(decorative: image, scale: scale).resizable().aspectRatio(contentMode: contentMode)
                }
            }
            .overlay {
                if media.kind != .image {
                    Image(systemName: "play.circle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.85))
                        .accessibilityHidden(true)
                }
            }
            .clipped()
            .frame(maxWidth: .infinity, maxHeight: maxHeight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label ?? (media.kind == .image ? media.altText : nil) ?? RowText.mediaLabel(media))
            // Without a description the label already says "Image".
            .accessibilityAddTraits(media.kind == .image && media.altText != nil ? .isImage : [])
            .task(id: media.url) {
                guard let url = media.kind == .image ? media.url : media.previewURL else { return }
                let request = MediaRequest(url: url, pixels: pixels ?? Int((maxHeight * max(aspect, 1) * scale).rounded()))
                if let loaded = await MediaImages.shared.load(request) {
                    image = loaded
                }
            }
    }
}
