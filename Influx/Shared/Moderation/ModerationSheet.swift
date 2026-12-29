// Reporting a post and blocking its author (ADR 0064), from a row's menu or
// from a post in the Reader. Muting asks nothing, so it has no sheet.
import SwiftUI
import InfluxKit

/// What the reader is about to do to a post or its author.
enum ModerationRequest: Identifiable {
    case report(Item)
    case block(Item)

    var id: String {
        switch self {
        case .report(let post): "report:\(post.mergeKey)"
        case .block(let post): "block:\(post.mergeKey)"
        }
    }
}

struct ModerationSheet: View {
    let request: ModerationRequest
    let interactions: RowInteractions
    let close: () -> Void
    /// Gets what to tell the reader once it is done.
    let done: (String) -> Void

    var body: some View {
        switch request {
        case .report(let post): ReportForm(post: post, interactions: interactions, close: close, done: done)
        case .block(let post): BlockForm(post: post, interactions: interactions, close: close, done: done)
        }
    }
}

private struct ReportForm: View {
    let post: Item
    let interactions: RowInteractions
    let close: () -> Void
    let done: (String) -> Void
    @State private var reason: ReportReason?
    @State private var note = ""
    @State private var mutes = false
    @State private var sending = false
    @State private var failure: String?
    @Environment(\.openURL) private var openURL

    /// Who reads the report. Nil for a post from a feed, which has no
    /// moderators to send one to, and from an account signed out here.
    private var service: (any ModerationConnector)? { interactions.moderation(for: post) }

    var body: some View {
        let service = service
        EntrySheet(title: "Report Post", confirmTitle: service == nil ? "Contact Us" : "Send Report", confirmID: "send-report",
                   isWorking: sending, canConfirm: service == nil || reason != nil,
                   cancel: { if !sending { close() } }, confirm: { if let service { send(to: service) } else { contact() } }) {
            VStack(alignment: .leading, spacing: 5) {
                Text(post.authorName).fontWeight(.semibold)
                if !post.authorHandle.isEmpty {
                    Text(post.authorHandle).font(.caption).foregroundStyle(.secondary)
                }
                // Never the words of a post the reader hasn't uncovered.
                Text(post.contentWarning?.reason ?? post.title ?? post.body)
                    .font(.system(.body, design: .serif))
                    .lineLimit(3)
            }
            if let service {
                FlatPicker(title: "What's wrong", selection: $reason,
                           options: (reason == nil ? [(nil, "Choose a reason")] : [])
                               + ReportReason.allCases.map { (Optional($0), $0.title) })
                    .disabled(sending)
                    .accessibilityIdentifier("report-reason")
                TextField("Anything they should know (optional)", text: $note, axis: .vertical)
                    .lineLimit(2...5)
                    .disabled(sending)
                    .accessibilityIdentifier("report-note")
                Text("The moderators at \(service.moderators) read it and decide what to do. They can see that you sent it.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("This came from a source you added, and Influx can't send a report there for you. Tell us about it: the link is copied for you to paste.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if post.canHideAuthor {
                FlatToggle(isOn: $mutes) { Text("Mute \(post.authorHandle) too") }
                    .disabled(sending)
                    .accessibilityIdentifier("report-mutes")
            }
            if let failure {
                Text(failure).font(.callout).accessibilityIdentifier("report-error")
            }
        }
        .interactiveDismissDisabled(sending)
    }

    private func send(to service: any ModerationConnector) {
        guard let reason, !sending else { return }
        sending = true
        failure = nil
        Task {
            defer { sending = false }
            do {
                try await service.report(ItemReference(post), reason: reason, note: note)
            } catch ConnectorError.unauthorized {
                failure = "Couldn't send the report. In Settings, open your account on \(service.moderators) and sign in again."
                return
            } catch {
                failure = RowInteractions.message(for: error, verb: "send the report")
                return
            }
            finish("Report sent to \(service.moderators).")
        }
    }

    private func contact() {
        if let url = post.url { Pasteboard.copy(url) }
        openURL(HelpLinks.contact)
        finish("The post's link is copied.")
    }

    private func finish(_ message: String) {
        Task {
            let muted = mutes ? " " + (await interactions.mute(authorOf: post)) : ""
            close()
            done(message + muted)
        }
    }
}

private struct BlockForm: View {
    let post: Item
    let interactions: RowInteractions
    let close: () -> Void
    let done: (String) -> Void
    @State private var working = false

    var body: some View {
        let service = interactions.moderation(for: post)?.moderators
        EntrySheet(title: "Block \(post.authorHandle)?", confirmTitle: "Block", confirmID: "block-confirm", isWorking: working,
                   cancel: { if !working { close() } }, confirm: block) {
            Text("\(post.authorHandle) can't see or reply to your posts\(service.map { " on \($0)" } ?? ""), and their posts leave Influx on all your devices.")
                .fixedSize(horizontal: false, vertical: true)
        }
        .interactiveDismissDisabled(working)
    }

    private func block() {
        guard !working else { return }
        working = true
        Task {
            let message = await interactions.block(authorOf: post)
            close()
            done(message)
        }
    }
}

extension Item {
    /// Whether the author can be muted: a post by someone with a handle.
    /// An article's author is its feed, which Settings removes.
    var canHideAuthor: Bool { kind == .post && !authorHandle.isEmpty }
}

extension RowInteractions {
    /// The stored copy a row is shown from, whose service takes the report.
    func moderatedPost(for row: TimelineRow) async -> Item? {
        guard var item = try? await translationStore.item(id: row.id) else { return nil }
        item.cover(with: row.contentWarning)
        return item
    }

    /// The service that takes reports, mutes and blocks for `post`.
    func moderation(for post: Item) -> (any ModerationConnector)? {
        connector(forSource: post.sourceID) as? any ModerationConnector
    }

    func mute(authorOf post: Item) async -> String {
        await hide(authorOf: post, as: "muted") { try await $0.mute(authorOf: ItemReference(post)) }
    }

    func block(authorOf post: Item) async -> String {
        await hide(authorOf: post, as: "blocked") { try await $0.block(authorOf: ItemReference(post)) }
    }

    /// Their posts leave Influx first, on every device: that works offline,
    /// signed out, and for a feed with no service behind it. Then the
    /// service is told, where there is one.
    private func hide(authorOf post: Item, as word: String, tell: (any ModerationConnector) async throws -> Void) async -> String {
        let name = post.authorHandle
        do {
            try await translationStore.hide(author: name)
        } catch {
            return "Couldn't hide \(name)."
        }
        guard let service = moderation(for: post) else { return "\(name) is \(word) in Influx. Undo it in the view's filters." }
        do {
            try await tell(service)
            return "\(name) is \(word) in Influx and on \(service.moderators)."
        } catch ConnectorError.unauthorized {
            // A Mastodon sign-in from before Influx asked to mute and block.
            return "\(name) is \(word) in Influx. To do it on \(service.moderators) too, open that account in Settings and sign in again."
        } catch {
            return "\(name) is \(word) in Influx, but \(service.moderators) didn't answer. Try again soon."
        }
    }

    /// The filters that hide authors, for a thread, whose posts the store
    /// never holds.
    func hidingAuthors(in thread: PostThread) async -> PostThread {
        guard let filters = try? await translationStore.filters() else { return thread }
        return thread.hiding(filters)
    }
}
