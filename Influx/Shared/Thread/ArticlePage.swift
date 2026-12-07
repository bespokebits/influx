import SwiftUI
import InfluxKit

/// Both a feed article and a link card use this destination in the Reader.
struct ArticleDestination: Hashable {
    var itemID: Int64?
    var url: URL?
    var title: String
    var source: String
    var avatar: String?
    var author: String?
    var date: Date?
    var summary: String

    init(row: TimelineRow, url: URL?) {
        itemID = row.id
        self.url = url
        title = row.title ?? row.sourceTitle
        source = row.sourceTitle
        avatar = row.authorAvatar
        author = row.authorName
        date = row.publishedAt
        summary = row.body
    }

    init(card: Item.LinkCard, url: URL) {
        self.url = url
        title = card.title
        source = card.site
        summary = card.summary ?? ""
    }
}

struct ArticlePage: View {
    let page: ArticleDestination
    let library: ArticleLibrary
    @State private var article: ReaderArticle?
    @State private var loading = true
    @State private var attempt = 0

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 10) {
                    if let avatar = page.avatar,
                       let media = Item.Media(kind: .image, url: avatar, width: 40, height: 40) {
                        RemoteImage(media: media, maxHeight: 40, pixels: 120)
                            .frame(width: 40, height: 40).clipShape(Circle())
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        if let author = page.author { Text(author).font(.headline) }
                        HStack {
                            Text(page.url?.host() ?? page.source)
                            if let date = page.date { Text(date, style: .date) }
                        }
                        .font(.caption)
                    }
                }
                Text(page.title)
                    .font(.system(.largeTitle, design: .serif, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if let article {
                    Text("\(article.minutes) min read · Saved on this device")
                        .font(.caption).foregroundStyle(.secondary)
                    Divider()
                    ForEach(article.paragraphs.indices, id: \.self) { i in
                        Text(Self.text(article.paragraphs[i]))
                            .font(.system(.title3, design: .serif)).lineSpacing(5)
                    }
                } else {
                    if !page.summary.isEmpty { Text(page.summary).font(.system(.title3, design: .serif)) }
                    if loading {
                        ProgressView("Loading article…")
                    } else {
                        Text("The full article is unavailable.").foregroundStyle(.secondary)
                        if page.url != nil { Button("Try Again") { attempt += 1 } }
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
            loading = true
            if let id = page.itemID { article = await library.feedArticle(for: id) }
            if let url = page.url, let pageArticle = await library.article(at: url) { article = pageArticle }
            loading = false
        }
    }

    private static func text(_ paragraph: ReaderArticle.Paragraph) -> AttributedString {
        let text = NSMutableAttributedString(string: paragraph.text)
        for link in paragraph.links {
            guard link.start >= 0, link.length > 0, link.start <= text.length - link.length,
                  let url = URL(string: link.url) else { continue }
            text.addAttribute(.link, value: url, range: NSRange(location: link.start, length: link.length))
        }
        return AttributedString(text)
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
            case .bluesky: Link("Open in Bluesky ↗", destination: url)
            case .claimingApp:
                Button("Open in App ↗", action: openInApp)
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens the post in the app for its link, or on the web if no app opens it.")
                    .accessibilityIdentifier("reader-open-in-app")
            case .none: EmptyView()
            }
            Button("Open in Web ↗", action: openWebsite)
                .buttonStyle(.plain)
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
        if let browser = WebBrowser.defaultApp() {
            NSWorkspace.shared.open([url], withApplicationAt: browser, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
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
}
#endif

#if os(iOS)
import SafariServices

private struct ReaderSafari: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
#endif
