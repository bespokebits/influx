// The Desk's reading pane (ADR 0059). It never closes: it shows the page
// the reader opened, or with nothing open the articles ahead of their place.
// It is the same on iPad and Mac.
import SwiftUI
import InfluxKit
#if os(macOS)
import AppKit
#endif

/// The pane, wherever it shows: beside the timeline, or slid over it.
struct ReadingPane: View {
    let desk: Desk
    let viewName: String

    var body: some View {
        #if os(macOS)
        // Hosted on its own, so the pages' navigation titles and toolbar
        // items never reach the main window's title or toolbar.
        PaneHost(desk: desk, viewName: viewName)
        #else
        ReadingPaneContent(desk: desk, viewName: viewName)
        #endif
    }
}

struct ReadingPaneContent: View {
    let desk: Desk
    let viewName: String

    var body: some View {
        Group {
            if let open = desk.open {
                VStack(spacing: 0) {
                    // A new page starts a new stack, with nothing pushed on it.
                    ReaderPaneStack(root: open, interactions: desk.interactions, close: { desk.close() })
                        .id(open.identity)
                    AheadFooter(desk: desk)
                }
            } else {
                AheadPage(desk: desk, viewName: viewName)
            }
        }
        .background(Color.paint(Broadsheet.paper))
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .tint(Color.paint(Broadsheet.ink))
        // A container, so the controls inside keep their own identifiers.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reading-pane")
    }
}

/// The Reader's pages in the pane: its own header, then a navigation stack
/// whose bar stays hidden, so the pane looks the same on iPad and Mac.
struct ReaderPaneStack: View {
    let root: ReaderDestination
    let interactions: RowInteractions
    let close: () -> Void
    @State private var path: [ReaderDestination] = []
    #if os(iOS)
    /// The page Open in Web shows in Safari.
    @State private var webPage: URL?
    #endif

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Color.paint(Broadsheet.rule)).frame(height: 1)
            NavigationStack(path: $path) {
                ReaderPage(destination: root, interactions: interactions)
                    #if os(iOS)
                    .toolbar(.hidden, for: .navigationBar)
                    #endif
                    .navigationDestination(for: ReaderDestination.self) {
                        ReaderPage(destination: $0, interactions: interactions)
                            #if os(iOS)
                            .toolbar(.hidden, for: .navigationBar)
                            #endif
                    }
            }
        }
        // A video played from the Reader stops with it.
        .onDisappear { VideoPlayback.stop() }
        #if os(iOS)
        .sheet(isPresented: Binding(get: { webPage != nil }, set: { if !$0 { webPage = nil } })) {
            if let webPage { ReaderSafari(url: webPage).ignoresSafeArea() }
        }
        #endif
    }

    /// Open in Web goes to the browser, as the Reader's own link does, and
    /// never to an app that claims the address: that is Open in App's.
    private func openInWeb(_ url: URL) {
        #if os(iOS)
        webPage = url
        #else
        WebBrowser.open(url)
        #endif
    }

    private var page: ReaderDestination { path.last ?? root }

    private var header: some View {
        HStack(spacing: 8) {
            if !path.isEmpty {
                Button { path.removeLast() } label: {
                    Image(systemName: "chevron.left").frame(width: 32, height: 32).contentShape(Rectangle())
                }
                .keyboardShortcut("[", modifiers: .command)
                .help("Back")
                .accessibilityLabel("Back")
            }
            Text(page.title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.paint(Broadsheet.ink2))
                .lineLimit(1)
                .padding(.leading, path.isEmpty ? 6 : 0)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            if let url = page.webURL {
                Button { openInWeb(url) } label: {
                    Text("Open in Web").font(.system(size: 15, weight: .medium))
                }
                .buttonStyle(.glass)
                .accessibilityIdentifier("pane-open-in-web")
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up")
                }
                .buttonStyle(.glass)
                .accessibilityLabel("Share")
            }
            Button(action: close) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.glass)
            .keyboardShortcut(.cancelAction)
            .help("Close (Esc)")
            .accessibilityLabel("Close")
            .accessibilityIdentifier("thread-done")
        }
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .padding(.horizontal, 16)
        .frame(height: 64)
    }
}

extension ReaderDestination {
    /// The page's own address on the web, for Open in Web and Share.
    var webURL: URL? {
        let address: String? = switch self {
        case .article(let article): article.url?.absoluteString
        case .quote(let quote): quote.url
        case .thread(let post, _), .post(let post, _): post.url
        }
        guard let address, let url = URL(string: address), ["https", "http"].contains(url.scheme?.lowercased()) else { return nil }
        return url
    }
}

/// Under an article that is one of those ahead: where it is among them,
/// and the next one.
private struct AheadFooter: View {
    let desk: Desk

    var body: some View {
        if let index = desk.openArticleIndex {
            VStack(spacing: 0) {
                Rectangle().fill(Color.paint(Broadsheet.rule)).frame(height: 1)
                HStack(spacing: 12) {
                    Text("Article \(index + 1) of \(desk.tally.ahead.articleCount) ahead")
                        .foregroundStyle(Color.paint(Broadsheet.ink2))
                    Spacer(minLength: 12)
                    if let next = desk.article(after: 1) {
                        Button { desk.read(next) } label: {
                            HStack(spacing: 6) {
                                Text("Next: \(next.title ?? next.sourceTitle)").lineLimit(1)
                                Image(systemName: "chevron.right")
                            }
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut("]", modifiers: .command)
                        .help("Next article ahead (⌘])")
                        .accessibilityIdentifier("pane-next-article")
                    }
                }
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 22)
                .frame(height: 56)
            }
        }
    }
}

#if os(macOS)
/// The pane hosted in a view of its own, as the Reader panel was: its
/// pages set navigation titles that are none of the window's.
private struct PaneHost: NSViewRepresentable {
    let desk: Desk
    let viewName: String

    func makeNSView(context: Context) -> NSHostingView<ReadingPaneContent> {
        let hosting = NSHostingView(rootView: ReadingPaneContent(desk: desk, viewName: viewName))
        hosting.sceneBridgingOptions = []
        return hosting
    }

    func updateNSView(_ hosting: NSHostingView<ReadingPaneContent>, context: Context) {
        hosting.rootView = ReadingPaneContent(desk: desk, viewName: viewName)
    }
}
#endif
