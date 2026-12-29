import InfluxKit
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

/// One presenter per window or sheet, so closing a menu or scrolling a
/// row away never drops the edit. Removal always asks about the named feed.
@MainActor @Observable
final class FeedActions {
    var editing: Source?
    var removing: Source?

    func items(for source: Source) -> [FlatMenuItem] {
        [
            .init(id: "edit-feed", title: "Edit Feed", symbol: "pencil") { self.editing = source },
            .init(id: "remove-feed", title: "Remove Feed", symbol: "trash", destructive: true) { self.removing = source }
        ]
    }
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
    var showPicture = false

    var body: some View {
        FlatMenuButton(items: { actions.items(for: source) }) {
            HStack(spacing: 6) {
                if showPicture, let picture = source.displayPicture {
                    FeedMark(picture: picture, color: source.displayColor)
                }
                Image(systemName: "ellipsis")
            }
            .frame(minWidth: 36, minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
            .flatConfirmation("Remove \(actions.removing?.displayTitle ?? "feed")?",
                              isPresented: Binding(get: { actions.removing != nil },
                                                   set: { if !$0 { actions.removing = nil } }),
                              message: "This removes the feed from all your devices that sync through iCloud.",
                              confirm: "Remove Feed", confirmID: "remove-feed-confirm") { [source = actions.removing] in
                if let source { Task { await feeds.delete(source) } }
            }
    }
}

struct FeedMark: View {
    let picture: String?
    let color: Int
    var size: CGFloat = 24
    @State private var loaded: (key: String, image: CGImage)?

    var body: some View {
        let tint = Color.paint(Broadsheet.sourceColor(color))
        if let picture, picture.hasPrefix("https:") || picture.hasPrefix("asset:") || picture.hasPrefix("seed:") {
            ZStack {
                if let loaded, loaded.key == picture {
                    Image(decorative: loaded.image, scale: 1)
                        .resizable().scaledToFill()
                } else {
                    SourceDot(color: tint)
                }
            }
            .frame(width: size, height: size).clipShape(Circle())
            .accessibilityHidden(true)
            .task(id: picture) {
                let request = MediaRequest(url: picture, pixels: 192, avatar: true)
                if let image = await MediaImages.shared.load(request), !Task.isCancelled {
                    loaded = (picture, image)
                }
            }
        } else if let picture {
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
    @State private var importing = false
    @State private var loading = false
    @State private var photo: FeedPhoto?
    #if os(iOS)
    @State private var selection: PhotosPickerItem?
    #endif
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
        guard !loading else { return false }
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
                        if let photo {
                            Image(decorative: photo.preview, scale: 1)
                                .resizable().frame(width: 48, height: 48).clipShape(Circle())
                        } else {
                            FeedMark(picture: previewPicture, color: color, size: 48)
                        }
                        VStack(alignment: .leading) {
                            Text(draft.title ?? original.title).font(.headline)
                            if let url = original.url { Text(SourceRow.site(of: url)).foregroundStyle(.secondary) }
                        }
                    }
                    heading("Title", enabled: draft.title != nil) { draft.title = nil }
                    TextField("Title", text: Binding(get: { draft.title ?? original.title }, set: { draft.title = $0 }))
                        .textFieldStyle(.plain)
                        .accessibilityIdentifier("feed-title")
                    if !loading && !canSave {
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
                                        if selected {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 16, weight: .bold))
                                                .foregroundStyle(.white)
                                                .accessibilityHidden(true)
                                        }
                                    }
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel(Self.colors[index])
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                    if source.kind == .rss {
                        heading("Picture or icon", enabled: draft.picture != nil && !loading) { choose(nil) }
                        picturePicker
                        FlatMenuButton(items: {
                            Self.icons.map { symbol, title in
                                FlatMenuItem(id: "icon-" + symbol, title: title, symbol: symbol,
                                             selected: draft.picture == symbol) { choose(symbol) }
                            }
                        }) {
                            Label("Choose Icon", systemImage: "globe")
                        }
                        .disabled(loading)
                        .accessibilityValue(pictureDescription)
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
        .presentationBackground(Color.paint(Broadsheet.paper))
        .sheetMenus()
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .background(Color.paint(Broadsheet.paper))
        #if os(macOS)
        .frame(minWidth: 430, idealWidth: 480, minHeight: 500, idealHeight: 620)
        .onDrop(of: [UTType.fileURL, UTType.image], isTargeted: nil, perform: drop)
        #endif
    }

    private var previewPicture: String? {
        if draft.picture == source.choices.picture { return original.displayPicture }
        return draft.picture ?? original.originalIcon
    }

    private var pictureDescription: String {
        if draft.picture?.hasPrefix("asset:") == true { return "Custom picture" }
        return Self.icons.first { $0.0 == draft.picture }?.1 ?? "Original"
    }

    private var picturePicker: some View {
        VStack(alignment: .leading, spacing: 16) {
            #if os(iOS)
            PhotosPicker(selection: $selection, matching: .images) {
                Label("Choose from Photos", systemImage: "photo")
            }
            .onChange(of: selection) { _, item in
                guard let item else { return }
                selection = nil
                load {
                    guard let data = try await item.loadTransferable(type: Data.self) else { throw FeedPhoto.Failure.invalid }
                    return try FeedPhoto.prepare(data)
                }
            }
            #endif
            Button("Choose from Files", systemImage: "folder") { importing = true }
                .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
                    guard case let .success(url) = result else { return }
                    load { try FeedPhoto.read(url) }
                }
            #if os(macOS)
            Text("You can also drag a picture here.").font(.footnote).foregroundStyle(.secondary)
            #endif
            if loading { ProgressView("Preparing picture") }
        }
        .disabled(loading)
    }

    private func choose(_ symbol: String?) {
        photo = nil
        failure = nil
        draft.picture = symbol
    }

    private func load(_ operation: @escaping @Sendable () async throws -> FeedPhoto) {
        guard !loading, !saving else { return }
        loading = true
        failure = nil
        Task {
            defer { loading = false }
            do {
                photo = try await Task.detached(priority: .userInitiated, operation: operation).value
                draft.picture = "asset:" + UUID().uuidString
            } catch {
                failure = "Couldn’t read this picture. Try another image."
            }
        }
    }

    #if os(macOS)
    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard source.kind == .rss, !saving, !loading, let provider = providers.first else { return false }
        let file = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        let type = file ? UTType.fileURL.identifier : UTType.image.identifier
        guard provider.hasItemConformingToTypeIdentifier(type) else { return false }
        let stream = AsyncStream<Data?>.makeStream()
        provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
            stream.continuation.yield(data)
            stream.continuation.finish()
        }
        load {
            for await data in stream.stream {
                guard let data else { break }
                if file {
                    guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else { break }
                    return try FeedPhoto.read(url)
                }
                return try FeedPhoto.prepare(data)
            }
            throw FeedPhoto.Failure.invalid
        }
        return true
    }
    #endif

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
        Text(label).textCase(.uppercase).font(.caption.bold()).fixedSize(horizontal: true, vertical: false).accessibilityAddTraits(.isHeader)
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
                try await feeds.edit(source, choices: choices, photo: photo?.bytes)
                dismiss()
            } catch {
                failure = "Couldn’t save this feed. Check that it’s still in your library."
            }
        }
    }
}
