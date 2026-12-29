import SwiftUI
import InfluxKit

/// Both a feed article and a link card use this destination in the Reader.
struct ArticleDestination: Hashable {
    var itemID: Int64?
    var url: URL?
    var title: String
    var source: String
    var avatar: String?
    var feedPicture: String?
    var feedTitle: String?
    var feedColor = 0
    var author: String?
    var date: Date?
    var summary: String
    /// Where the full text comes from in place of the page, for a rich
    /// post's link card; nil for every other page.
    var longform: Longform?

    /// A rich post's long-form article (ADR 0031), shown in place of the
    /// page its card links to, which the Reader can't read: already read
    /// with the post's thread, or read from it when the page opens. When
    /// the thread can't be read or carries none, the page is read as any
    /// other.
    enum Longform: Hashable {
        case article(ReaderArticle)
        /// The stored rich post whose thread carries it.
        case post(itemID: Int64)

        var article: ReaderArticle? {
            switch self {
            case .article(let article): article
            case .post: nil
            }
        }
    }

    init(row: TimelineRow, url: URL?) {
        itemID = row.id
        self.url = url
        title = row.title ?? row.sourceTitle
        source = row.sourceTitle
        avatar = row.authorAvatar
        feedPicture = row.feedPicture
        feedTitle = row.feedTitle
        feedColor = row.colorIndex
        author = row.authorName
        date = row.publishedAt
        summary = row.body
    }

    init(card: Item.LinkCard, url: URL, longform: Longform? = nil) {
        self.url = url
        title = card.title
        source = card.site
        summary = card.summary ?? ""
        self.longform = longform
    }
}

struct ArticlePage: View {
    let page: ArticleDestination
    let library: ArticleLibrary
    let interactions: RowInteractions
    @State private var article: ReaderArticle?
    @State private var loading = true
    @State private var attempt = 0
    /// Whether `article` is a rich post's long-form article, read from its
    /// thread rather than kept on this device.
    @State private var fromPost = false

    /// What the page shows: one read here, or the long-form article the
    /// page was opened with, at once.
    private var shown: ReaderArticle? { article ?? page.longform?.article }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 10) {
                    if let picture = page.feedPicture {
                        FeedMark(picture: picture, color: page.feedColor, size: 40)
                    } else if let avatar = page.avatar,
                       let media = Item.Media(kind: .image, url: avatar, width: 40, height: 40) {
                        RemoteImage(media: media, maxHeight: 40, pixels: 120)
                            .frame(width: 40, height: 40).clipShape(Circle())
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        // The writer named on the page beats the feed's name, which stands in when
                        // the feed entry has no author of its own.
                        if let author = shown?.byline ?? page.author { Text(author).font(.headline) }
                        // One small line: where it's from and when, in the reader's own time zone.
                        HStack {
                            Text(page.feedTitle ?? page.url?.host() ?? page.source)
                            if let date = page.date ?? shown?.published {
                                Text(date.formatted(date: .abbreviated, time: .shortened))
                            }
                        }
                        .font(.caption)
                    }
                }
                Text(page.title)
                    .font(.system(.largeTitle, design: .serif, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if let article = shown {
                    Group {
                        // A long-form article is read from its post's thread, not kept here.
                        if fromPost || page.longform?.article != nil {
                            Text("\(article.minutes) min read")
                        } else {
                            Text("\(article.minutes) min read · Saved on this device")
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    Divider()
                    let blocks = article.blocks(under: page.title)
                    ForEach(blocks.indices, id: \.self) { i in
                        ArticleBlock(block: blocks[i])
                    }
                } else {
                    if !page.summary.isEmpty { Text(page.summary).font(.system(.title3, design: .serif)) }
                    if loading {
                        ProgressView("Loading article…")
                    } else {
                        Text("The full article is unavailable.").foregroundStyle(.secondary)
                        if page.url != nil { Button("Try Again") { attempt += 1 }.buttonStyle(PillButtonStyle()) }
                    }
                }
                Divider()
                if let url = page.url { ReaderExternalLinks(url: url) }
            }
            .textSelection(.enabled)
            .frame(maxWidth: 620, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .tint(Color.paint(Broadsheet.ink))
        .background(Color.paint(Broadsheet.paper))
        .navigationTitle(page.source)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: attempt) {
            // Opened with its long-form article: nothing to read.
            guard page.longform?.article == nil else {
                loading = false
                return
            }
            loading = true
            if case .post(let itemID)? = page.longform, let found = await interactions.longform(ofPost: itemID) {
                article = found
                fromPost = true
                loading = false
                return
            }
            if let id = page.itemID { article = await library.feedArticle(for: id) }
            if let url = page.url, let pageArticle = await library.article(at: url) { article = pageArticle }
            loading = false
        }
    }

}

/// One block of a Reader article, drawn by its kind.
private struct ArticleBlock: View {
    let block: ReaderArticle.Paragraph

    var body: some View {
        switch block.kind {
        case .heading?:
            Text(Self.text(block))
                .font(.system(.title2, design: .serif, weight: .bold))
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 8)
        case .subheading?:
            Text(Self.text(block))
                .font(.system(.title3, design: .serif, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 4)
        case .standfirst?:
            Text(Self.text(block))
                .font(.system(.title3, design: .serif))
                .foregroundStyle(.secondary)
                .lineSpacing(4)
        case .quote?:
            Text(Self.text(block))
                .font(.system(.title3, design: .serif).italic())
                .lineSpacing(5)
                .padding(.leading, 14)
                .overlay(alignment: .leading) {
                    Rectangle().fill(.secondary).frame(width: 2)
                }
        case .item?:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: block.number.map { "\($0)." } ?? "•")
                Text(Self.text(block)).lineSpacing(5)
            }
            .font(.system(.title3, design: .serif))
        case .caption?:
            Text(Self.text(block))
                .font(.caption)
                .foregroundStyle(.secondary)
        case .image?:
            if let image = block.image, let media = Self.media(for: image) {
                VStack(alignment: .leading, spacing: 6) {
                    RemoteImage(media: media, maxHeight: 560, contentMode: .fit, pixels: 1600)
                        .keepingPictureSize(media, maxHeight: 560, alignment: .center)
                    if !block.text.isEmpty {
                        Text(Self.text(block))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
        case nil:
            Text(Self.text(block))
                .font(.system(.title3, design: .serif))
                .lineSpacing(5)
        }
    }

    /// Words with their links, underlined so they read as links in ink.
    /// The picture as media for RemoteImage. Width and height come as a pair or not at all; without
    /// them a 3:2 frame holds the place until the picture loads.
    static func media(for image: ReaderArticle.Image) -> Item.Media? {
        let size = image.width.flatMap { width in image.height.map { (width, $0) } } ?? (3, 2)
        return Item.Media(kind: .image, url: image.url, width: size.0, height: size.1, altText: image.alt)
    }

    static func text(_ paragraph: ReaderArticle.Paragraph) -> AttributedString {
        var text = AttributedString(paragraph.text)
        let length = paragraph.text.utf16.count
        for link in paragraph.links {
            guard link.start >= 0, link.length > 0, link.start <= length - link.length,
                  let url = URL(string: link.url),
                  let range = Range(NSRange(location: link.start, length: link.length), in: text) else { continue }
            text[range].link = url
            text[range][AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] = .single
        }
        return text
    }
}

/// Where a post's link can go besides the web.
enum ReaderAppLink: Equatable {
    case none
    /// Bluesky's own app, which claims every Bluesky post link.
    case bluesky
    /// On iPhone, a Sammy feed post's link goes to whichever installed app
    /// claims it (its source's own app), or to the web when none does.
    case claimingApp

    static func forPost(sourceID: String) -> Self {
        if sourceID.hasPrefix("bluesky:") { return .bluesky }
        #if os(iOS)
        if sourceID.hasPrefix("sammy:") { return .claimingApp }
        #endif
        return .none
    }
}

/// An explicit web escape from the native Reader. The separate app link
/// lets the OS hand the post to the installed app.
struct ReaderExternalLinks: View {
    let url: URL
    var app: ReaderAppLink = .none
    #if os(iOS)
    @State private var showingSafari = false
    #endif

    var body: some View {
        HStack(spacing: 18) {
            switch app {
            case .bluesky:
                Link("Open in Bluesky ↗", destination: url)
                    .accessibilityLabel("Open in Bluesky")
            case .claimingApp:
                Button("Open in App ↗", action: openInApp)
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open in App")
                    .accessibilityHint("Opens the post in the app for its link, or on the web if no app opens it.")
                    .accessibilityIdentifier("reader-open-in-app")
            case .none: EmptyView()
            }
            Button("Open in Web ↗", action: openWebsite)
                .buttonStyle(.plain)
                .accessibilityLabel("Open in Web")
        }
        .font(.callout.weight(.medium))
        #if os(iOS)
        .sheet(isPresented: $showingSafari) { ReaderSafari(url: url).ignoresSafeArea() }
        #endif
    }

    /// Only an app that claims the link opens it here: with none, the post
    /// opens on the web as Open in Web would.
    private func openInApp() {
        #if os(iOS)
        UIApplication.shared.open(url, options: [.universalLinksOnly: true]) { opened in
            if !opened { showingSafari = true }
        }
        #else
        NSWorkspace.shared.open(url)
        #endif
    }

    private func openWebsite() {
        #if os(iOS)
        showingSafari = true
        #else
        WebBrowser.open(url)
        #endif
    }
}

#if os(macOS)
import AppKit

/// The browser a web page opens in on the Mac: the one set as default in
/// System Settings, named outright so the page opens there and not in an
/// app that claims its link.
enum WebBrowser {
    /// A web address with no host, so it asks for the app that opens web
    /// pages, which no app's claim on its own links can match.
    static let probe = URL(string: "https:")!

    static func defaultApp() -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: probe)
    }

    /// Opens `url` in the default browser, never in an app that claims it.
    static func open(_ url: URL) {
        if let browser = defaultApp() {
            NSWorkspace.shared.open([url], withApplicationAt: browser, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }
}
#endif

#if os(iOS)
import SafariServices

struct ReaderSafari: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
#endif
