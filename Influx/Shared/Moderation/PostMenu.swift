// What a post in the Reader offers beside its actions, and the cover over
// one marked adult or sensitive (ADR 0064).
import SwiftUI
import InfluxKit

/// The "…" at the end of a post's actions: report it, mute or block its
/// author.
struct PostMenu: View {
    let post: Item
    let choose: (ItemAction) -> Void

    var body: some View {
        FlatMenuButton(items: { Self.items(for: post, choose: choose) }) {
            Image(systemName: "ellipsis")
                .foregroundStyle(Color.paint(Broadsheet.ink2))
                .frame(minWidth: 32, minHeight: 32, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("More")
        .accessibilityIdentifier("post-more")
    }

    static func items(for post: Item, blocks: Bool = true, choose: @escaping (ItemAction) -> Void) -> [FlatMenuItem] {
        var items = [FlatMenuItem(id: "post-report", title: ItemAction.report.title, symbol: ItemAction.report.symbol) { choose(.report) }]
        guard post.canHideAuthor else { return items }
        items.append(FlatMenuItem(id: "post-mute", title: "Mute \(post.authorHandle)", symbol: ItemAction.mute.symbol) { choose(.mute) })
        if blocks {
            items.append(FlatMenuItem(id: "post-block", title: "Block \(post.authorHandle)…", symbol: ItemAction.block.symbol) { choose(.block) })
        }
        return items
    }
}

/// The same for a quoted post. All that is known of it is its card, so a
/// report goes to us and a mute stays in Influx.
struct QuoteMenu: View {
    let quote: Item.Quote
    let interactions: RowInteractions
    @State private var moderating: ModerationRequest?
    @State private var notice: String?

    private var post: Item {
        Item(sourceID: "", remoteID: quote.mergeKey, kind: .post, mergeKey: quote.mergeKey, authorName: quote.authorName,
             authorHandle: quote.authorHandle, body: quote.body, url: quote.url, publishedAt: .distantPast, fetchedAt: .distantPast)
    }

    var body: some View {
        if let notice {
            Text(notice).font(.footnote).foregroundStyle(Color.paint(Broadsheet.ink2)).multilineTextAlignment(.trailing)
        } else {
            FlatMenuButton(items: { PostMenu.items(for: post, blocks: false, choose: choose) }) {
                Image(systemName: "ellipsis").frame(minWidth: 32, minHeight: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("More")
            .accessibilityIdentifier("post-more")
            .sheet(item: $moderating) { request in
                ModerationSheet(request: request, interactions: interactions) { moderating = nil } done: { notice = $0 }
            }
        }
    }

    private func choose(_ action: ItemAction) {
        switch action {
        case .report: moderating = .report(post)
        case .mute: Task { notice = await interactions.mute(authorOf: post) }
        default: break
        }
    }
}

/// Stands where a covered post's pictures, or all of it, would be.
struct PostCover: View {
    let warning: Item.ContentWarning
    let show: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "eye.slash").accessibilityHidden(true)
            Text(warning.reason)
                .font(.system(.body, design: .serif))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button("Show", action: show)
                .buttonStyle(PillButtonStyle(verticalPadding: 6))
                .accessibilityLabel("Show this post")
                .accessibilityIdentifier("show-covered-post")
        }
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .padding(12)
        .background(Color.paint(Broadsheet.wash))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("post-cover")
    }
}
