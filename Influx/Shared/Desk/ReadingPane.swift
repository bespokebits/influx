// A selected page in the Desk (ADR 0059).
import SwiftUI
import InfluxKit
#if os(macOS)
import AppKit
#endif

/// The pane, wherever it shows: beside the timeline, or slid over it.
struct ReadingPane: View {
    let desk: Desk

    var body: some View {
        #if os(macOS)
        // Hosted on its own, so the pages' navigation titles and toolbar
        // items never reach the main window's title or toolbar.
        PaneHost(desk: desk)
        #else
        ReadingPaneContent(desk: desk)
        #endif
    }
}

struct ReadingPaneContent: View {
    let desk: Desk

    var body: some View {
        ZStack {
            Color.paint(Broadsheet.paper)
            if let open = desk.open {
                // A new page starts a new stack, with nothing pushed on it.
                ReaderPaneStack(root: open, interactions: desk.interactions, close: { desk.close() })
                    .id(open.identity)
            }
        }
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .tint(Color.paint(Broadsheet.ink))
        // A container, so the controls inside keep their own identifiers.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reading-pane")
        #if os(macOS)
        // PaneHost puts this view in its own NSHostingView, outside the window's menu host.
        .sheetMenus()
        #endif
    }
}

/// The Reader's pages in the pane under its own header, so the pane looks
/// the same on iPad and Mac. The iPad keeps them in a navigation stack with
/// its bar hidden. A stack on the Mac takes a pushed page to the window: its
/// toolbar gets the title and a back button on glass. So the Mac's pane
/// lays its pages on top of each other itself, each keeping its place.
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
            #if os(iOS)
            NavigationStack(path: $path) {
                ReaderPage(destination: root, interactions: interactions)
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationDestination(for: ReaderDestination.self) {
                        ReaderPage(destination: $0, interactions: interactions)
                            .toolbar(.hidden, for: .navigationBar)
                    }
            }
            #else
            ZStack {
                ForEach(Array(([root] + path).enumerated()), id: \.offset) { index, destination in
                    let onTop = index == path.count
                    ReaderPage(destination: destination, interactions: interactions)
                        .opacity(onTop ? 1 : 0)
                        .disabled(!onTop)
                        .accessibilityHidden(!onTop)
                        .environment(\.isTopReaderPage, onTop)
                }
            }
            .environment(\.openReaderPage, { path.append($0) })
            #endif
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
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(FlatButtonStyle())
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
                .buttonStyle(FlatButtonStyle())
                .accessibilityIdentifier("pane-open-in-web")
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up")
                }
                .buttonStyle(FlatButtonStyle())
                .accessibilityLabel("Share")
            }
            Button(action: close) {
                Image(systemName: "xmark")
            }
            .buttonStyle(FlatButtonStyle())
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

#if os(macOS)
/// Hosts the pane separately so its page titles stay out of the main window.
private struct PaneHost: NSViewRepresentable {
    let desk: Desk

    func makeNSView(context: Context) -> NSHostingView<ReadingPaneContent> {
        let hosting = NSHostingView(rootView: ReadingPaneContent(desk: desk))
        hosting.sceneBridgingOptions = []
        return hosting
    }

    func updateNSView(_ hosting: NSHostingView<ReadingPaneContent>, context: Context) {
        hosting.rootView = ReadingPaneContent(desk: desk)
    }
}
#endif
