import InfluxKit
import SwiftUI

/// One presenter per window or sheet, so closing a menu or scrolling a
/// row away never drops the edit. Removal always asks about the named feed.
@MainActor @Observable
final class FeedActions {
    var editing: Source?
    var removing: Source?
}

struct FeedButtons: View {
    let source: Source
    let actions: FeedActions

    var body: some View {
        Button("Edit Feed", systemImage: "pencil") { actions.editing = source }
            .accessibilityIdentifier("edit-feed")
        Button("Remove Feed", systemImage: "trash", role: .destructive) { actions.removing = source }
            .accessibilityIdentifier("remove-feed")
    }
}

struct FeedMenu: View {
    let source: Source
    let actions: FeedActions

    var body: some View {
        Menu {
            FeedButtons(source: source, actions: actions)
        } label: {
            Image(systemName: "ellipsis")
                .frame(minWidth: 36, minHeight: 36)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .accessibilityLabel("Actions for \(source.displayTitle)")
        .accessibilityIdentifier("feed-actions")
        .help("Actions for \(source.displayTitle)")
    }
}

struct FeedDialogs: ViewModifier {
    let feeds: Feeds
    @Bindable var actions: FeedActions

    func body(content: Content) -> some View {
        content
            .sheet(item: $actions.editing) { source in
                FeedEditor(source: source, feeds: feeds)
            }
            .confirmationDialog("Remove \(actions.removing?.displayTitle ?? "feed")?",
                                isPresented: Binding(get: { actions.removing != nil },
                                                     set: { if !$0 { actions.removing = nil } }),
                                titleVisibility: .visible, presenting: actions.removing) { source in
                Button("Remove Feed", role: .destructive) { Task { await feeds.delete(source) } }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This removes the feed from all your devices that sync through iCloud.")
            }
    }
}

struct FeedMark: View {
    let picture: String?
    let color: Int
    var size: CGFloat = 24

    var body: some View {
        let tint = Color.paint(Broadsheet.sourceColor(color))
        if let picture, !picture.hasPrefix("asset:") {
            Image(systemName: picture)
                .resizable().scaledToFit()
                .frame(width: size * 0.60, height: size * 0.60)
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(tint, in: Circle())
                .accessibilityHidden(true)
        } else {
            SourceDot(color: tint)
        }
    }
}

struct FeedEditor: View {
    let source: Source
    let feeds: Feeds
    @Environment(\.dismiss) private var dismiss
    @State private var draft: FeedChoices
    @State private var saving = false
    @State private var failure: String?

    init(source: Source, feeds: Feeds) {
        self.source = source
        self.feeds = feeds
        _draft = State(initialValue: source.choices)
    }

    private static let colors = ["Blue", "Indigo", "Purple", "Red", "Pink", "Green", "Orange"]
    private static let icons = [
        ("newspaper.fill", "News"), ("book.fill", "Book"), ("mountain.2.fill", "Mountains"),
        ("leaf.fill", "Leaf"), ("globe", "Globe"), ("star.fill", "Star"),
        ("heart.fill", "Heart"), ("music.note", "Music"), ("camera.fill", "Camera"),
        ("sportscourt.fill", "Sport"), ("fork.knife", "Food"), ("desktopcomputer", "Computer")
    ]

    private var original: Source { feeds.sources.first { $0.id == source.id } ?? source }
    private var color: Int { draft.color ?? original.colorIndex }
    private var canSave: Bool {
        guard let title = draft.title else { return true }
        return !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && title.utf16.count <= TimelineRow.nameLimit
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("Save", action: save)
                    .fontWeight(.semibold)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                    .accessibilityIdentifier("save-feed")
            }
            .padding()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Edit Feed").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    HStack(spacing: 12) {
                        FeedMark(picture: draft.picture, color: color, size: 48)
                        VStack(alignment: .leading) {
                            Text(draft.title ?? original.title).font(.headline)
                            if let url = original.url { Text(SourceRow.site(of: url)).foregroundStyle(.secondary) }
                        }
                    }
                    heading("Title", enabled: draft.title != nil) { draft.title = nil }
                    TextField("Title", text: Binding(get: { draft.title ?? original.title }, set: { draft.title = $0 }))
                        .textFieldStyle(.plain)
                        .accessibilityIdentifier("feed-title")
                    if !canSave {
                        Text("Enter a title of up to \(TimelineRow.nameLimit) characters.").font(.footnote)
                    }
                    heading("Color", enabled: draft.color != nil) { draft.color = nil }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 0)]) {
                        ForEach(Self.colors.indices, id: \.self) { index in
                            let selected = Broadsheet.sourceColor(color) == Broadsheet.sourceColor(index)
                            Button { draft.color = index } label: {
                                Circle().fill(Color.paint(Broadsheet.sourceColor(index)))
                                    .frame(width: 32, height: 32)
                                    .overlay {
                                        if selected { Image(systemName: "checkmark").font(.body.bold()).foregroundStyle(.white) }
                                    }
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel(Self.colors[index])
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                    if source.kind == .rss {
                        heading("Picture or icon", enabled: draft.picture != nil) { draft.picture = nil }
                        Menu {
                            ForEach(Self.icons.indices, id: \.self) { index in
                                let icon = Self.icons[index]
                                Button(icon.1, systemImage: icon.0) { draft.picture = icon.0 }
                            }
                        } label: {
                            Label("Choose Icon", systemImage: "globe")
                        }
                        .accessibilityValue(Self.icons.first { $0.0 == draft.picture }?.1 ?? "Original")
                    }
                    if let failure { Text(failure).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
        }
        .buttonStyle(.plain)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .background(Color.paint(Broadsheet.paper))
        #if os(macOS)
        .frame(minWidth: 430, idealWidth: 480, minHeight: 500, idealHeight: 620)
        #endif
    }

    private func heading(_ label: String, enabled: Bool, reset: @escaping () -> Void) -> some View {
        VStack {
            ViewThatFits(in: .horizontal) {
                HStack { headingContent(label, enabled: enabled, reset: reset) }
                VStack(alignment: .leading) { headingContent(label, enabled: enabled, reset: reset) }
            }
            Divider()
        }
    }

    @ViewBuilder
    private func headingContent(_ label: String, enabled: Bool, reset: @escaping () -> Void) -> some View {
        Text(label.uppercased()).font(.caption.bold()).fixedSize(horizontal: true, vertical: false).accessibilityAddTraits(.isHeader)
        Spacer(minLength: 8)
        Button("Use original", action: reset)
            .font(.subheadline)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(!enabled)
            .accessibilityLabel("Use original \(label.lowercased())")
    }

    private func save() {
        guard !saving, canSave else { return }
        saving = true
        var choices = draft
        choices.title = choices.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { saving = false }
            do {
                try await feeds.edit(source, choices: choices)
                dismiss()
            } catch {
                failure = "Couldn’t save this feed. Check that it’s still in your library."
            }
        }
    }
}
