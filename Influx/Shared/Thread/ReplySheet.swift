import SwiftUI
import InfluxKit

struct ReplySheet: View {
    let post: Item
    let interactions: RowInteractions
    let posted: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var options: ReplyOptions?
    @State private var visibility: ReplyVisibility?
    @State private var failure: String?
    @State private var sending = false
    @State private var draft = ReplyDraftID()
    @FocusState private var editing: Bool

    init(post: Item, interactions: RowInteractions, posted: @escaping () -> Void) {
        self.post = post
        self.interactions = interactions
        self.posted = posted
        _text = State(initialValue: post.authorHandle.isEmpty ? "" : post.authorHandle + " ")
    }

    var body: some View {
        EntrySheet(title: "Reply", confirmTitle: "Reply", confirmID: "send-reply", isWorking: sending,
                   canConfirm: canSend, cancel: { if !sending { dismiss() } }, confirm: send) {
            VStack(alignment: .leading, spacing: 5) {
                Text(post.authorName).fontWeight(.semibold)
                Text(post.authorHandle).font(.caption).foregroundStyle(.secondary)
                // A covered post keeps its cover here: Reply doesn't wait for Show.
                Text(coveredBy ?? post.body).font(.system(.body, design: .serif)).lineLimit(3)
            }
            Text("Your reply").font(.caption)
            TextEditor(text: $text)
                .frame(minHeight: 100)
                .focused($editing)
                .accessibilityLabel("Your reply")
                .disabled(sending)
            if let options {
                Text("From \(options.account)").font(.caption)
                if !options.visibilities.isEmpty {
                    FlatPicker(title: "Visibility", selection: $visibility,
                               options: (visibility == nil ? [(nil, "Choose visibility")] : [])
                                   + options.visibilities.map { (Optional($0), $0.title) })
                    .disabled(sending)
                }
                Text("\(options.remaining(text)) characters left").font(.caption)
            } else if failure == nil {
                ProgressView("Checking reply settings…")
            }
            if let failure {
                Text(failure).font(.callout)
                if options == nil { Button("Try Again") { Task { await prepare() } } }
            }
        }
        .interactiveDismissDisabled(sending)
        .task { editing = true; await prepare() }
        .onChange(of: text) { draft = ReplyDraftID() }
        .onChange(of: visibility) { draft = ReplyDraftID() }
    }

    private var coveredBy: String? {
        post.contentWarning.flatMap { $0.coversText ? $0.reason : nil }
    }

    private var canSend: Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let options, options.visibilities.isEmpty || visibility != nil else { return false }
        return !sending && !trimmed.isEmpty && trimmed != post.authorHandle && options.remaining(text) >= 0
    }

    private func prepare() async {
        failure = nil
        do {
            guard let connector = interactions.replyConnector(for: post) else { throw ConnectorError.unauthorized }
            let loaded = try await connector.replyOptions(for: ItemReference(post))
            visibility = loaded.initialVisibility
            options = loaded
        } catch {
            failure = RowInteractions.message(for: error, verb: "load reply settings")
        }
    }

    private func send() {
        guard canSend, let options else { return }
        sending = true
        failure = nil
        Task {
            defer { sending = false }
            do {
                guard let connector = interactions.replyConnector(for: post) else { throw ConnectorError.unauthorized }
                try await connector.reply(to: ItemReference(post), text: text, options: options, visibility: visibility, draft: draft)
                dismiss()
                posted()
            } catch {
                failure = RowInteractions.message(for: error, verb: "send the reply")
            }
        }
    }
}
