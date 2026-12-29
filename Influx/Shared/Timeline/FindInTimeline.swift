// Find in Timeline (ADR 0024): a search over the rows the timeline is
// showing, made ready and searched off the main thread. Typing replaces the
// timeline with a list of the rows that match; choosing one brings the
// timeline back at that row, with a way back to where the reader was.
import SwiftUI
import InfluxKit
#if os(macOS)
import AppKit
#endif

/// A window's Find in Timeline. The shell keeps one per window, beside
/// `TimelineJumps`, which leads it to the timeline showing.
@MainActor
@Observable
final class TimelineFind {
    /// Whether Find is open. The Mac toolbar field is always visible.
    var isPresented = false {
        didSet { if !isPresented, oldValue { query = "" } }
    }
    /// What the reader typed. Each change searches again, cancelling the
    /// search before.
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            #if os(macOS)
            selectedIndex = nil
            // The toolbar field is always editable, even without a menu request.
            if !query.isEmpty && !isPresented { isPresented = true }
            #endif
            search()
        }
    }
    /// The matching rows, in timeline order.
    private(set) var results: [TimelineRow] = []
    /// The words the results matched, for marking them in the list.
    private(set) var words: [String] = []
    /// Whether `results` answers the current query, so "no matches" isn't
    /// shown while a search is still running.
    private(set) var isCurrent = true
    #if os(macOS)
    /// The toolbar lives outside the content view's SwiftUI focus scope.
    @ObservationIgnored fileprivate(set) weak var field: NSTextField?
    #else
    /// Goes up each time the field should take the keyboard.
    private(set) var focusRequest = 0
    #endif

    @ObservationIgnored private let jumps: TimelineJumps
    /// The rows last made ready, and which timeline, and which version of
    /// its rows, they came from. Each timeline counts its own versions, so
    /// a version means nothing without its timeline.
    @ObservationIgnored private var prepared: (timeline: ObjectIdentifier, version: Int, rows: SearchableRows)?
    @ObservationIgnored private var searching: Task<Void, Never>?

    init(jumps: TimelineJumps) {
        self.jumps = jumps
    }

    /// Whether the results list stands in for the timeline.
    var showsResults: Bool { isPresented && !TimelineSearch(query).isEmpty }

    #if os(macOS)
    private(set) var selectedIndex: Int?
    var selectedResult: TimelineRow? { selectedIndex.map { results[$0] } }
    var canMoveMatch: Bool { showsResults && isCurrent && !results.isEmpty }

    func moveMatch(backward: Bool) {
        guard canMoveMatch else { return }
        let start = selectedIndex ?? (backward ? 0 : -1)
        selectedIndex = (start + (backward ? results.count - 1 : 1)) % results.count
    }

    func submit() {
        if canMoveMatch, let row = selectedResult ?? results.last { choose(row) }
    }
    #endif

    var matchCount: String {
        #if os(macOS)
        if let selectedIndex, results.count > 1 { return "\(selectedIndex + 1) of \(results.count) matches" }
        #endif
        return results.count == 1 ? "1 match" : "\(results.count) matches"
    }

    /// ⌘F, or the search button: shows the field and gives it the keyboard.
    func begin() {
        isPresented = true
        #if os(macOS)
        if let field { field.window?.makeFirstResponder(field) }
        #else
        focusRequest += 1
        #endif
    }

    /// Esc or Cancel: back to the timeline where it was.
    func cancel() {
        isPresented = false
        #if os(macOS)
        if field?.currentEditor() != nil { field?.window?.makeFirstResponder(nil) }
        #endif
    }

    /// A result chosen: the timeline comes back at that row.
    func choose(_ row: TimelineRow) {
        let key = row.mergeKey
        cancel()
        // After the list has gone, so the timeline is on screen to move.
        Task { [jumps] in
            jumps.timeline?.jump(toResult: key)
        }
    }

    private func search() {
        searching?.cancel()
        #if os(macOS)
        if jumps.timeline.map(ObjectIdentifier.init) != prepared?.timeline { selectedIndex = nil }
        #endif
        let search = TimelineSearch(query)
        guard !search.isEmpty, let timeline = jumps.timeline else {
            searching = nil
            results = []
            words = []
            isCurrent = true
            return
        }
        isCurrent = false
        let (rows, version) = timeline.searchRows
        let id = ObjectIdentifier(timeline)
        let ready = prepared.flatMap { $0.timeline == id && $0.version == version ? $0.rows : nil }
        searching = Task.detached(priority: .userInitiated) { [weak self] in
            let searchable = ready ?? SearchableRows(rows)
            guard let found = try? searchable.results(for: search) else { return }
            await self?.finish(found, words: search.words, rows: searchable, timeline: id, version: version)
        }
    }

    /// The timeline's rows changed, or another timeline took over: an open
    /// search runs again over the new rows.
    func rowsChanged() {
        if showsResults { search() }
    }

    private func finish(_ found: [TimelineRow], words: [String], rows: SearchableRows, timeline: ObjectIdentifier, version: Int) {
        // Superseded: a newer query, or newer rows, has its own search.
        guard TimelineSearch(query).words == words,
              let current = jumps.timeline, ObjectIdentifier(current) == timeline, current.searchRows.version == version
        else { return }
        prepared = (timeline, version, rows)
        #if os(macOS)
        // A refresh or resize can move a match. Return should still open
        // the highlighted post, even if a different copy now represents it.
        if let selected = selectedResult {
            selectedIndex = found.firstIndex { $0.mergeKey == selected.mergeKey }
        }
        #endif
        results = found
        self.words = words
        isCurrent = true
    }
}

/// What stands in for the timeline while the reader types: the matching
/// rows, newest at the bottom like the timeline.
struct FindResults: View {
    let find: TimelineFind

    var body: some View {
        ZStack {
            Color(Broadsheet.paper)
            if find.results.isEmpty {
                if find.isCurrent {
                    ContentUnavailableView.search(text: find.query)
                        .accessibilityIdentifier("find-no-results")
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(find.results) { row in
                            Button { find.choose(row) } label: {
                                FindResultRow(row: row, words: find.words)
                            }
                            .buttonStyle(.plain)
                            #if os(macOS)
                            .background(find.selectedResult?.id == row.id ? Color.paint(Broadsheet.selected) : Color.clear)
                            .accessibilityAddTraits(find.selectedResult?.id == row.id ? .isSelected : [])
                            .id(row.id)
                            #endif
                            .accessibilityIdentifier("find-result")
                            Rectangle()
                                .fill(Color(Broadsheet.rule))
                                .frame(height: 1 / 2)
                        }
                    }
                }
                .defaultScrollAnchor(.bottom)
                // Scrolling the matches puts the phone's keyboard away, so
                // they have the whole screen.
                .scrollDismissesKeyboard(.immediately)
                .accessibilityIdentifier("find-results")
                // Under the newest match, where the list opens, so it's
                // always in view.
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    Text(find.matchCount)
                        .font(.system(.footnote, design: .serif))
                        .foregroundStyle(Color(Broadsheet.ink2))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(Color(Broadsheet.paper))
                        .accessibilityIdentifier("find-count")
                }
            }
        }
        #if os(macOS)
        .onExitCommand { find.cancel() }
        #endif
    }
}

/// One match: the source dot, who and when, then the headline and the
/// text around the first match, with the matching words in bold.
struct FindResultRow: View {
    let row: TimelineRow
    let words: [String]

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle()
                .fill(Color(Broadsheet.sourceColor(row.colorIndex)))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(Self.marked(row.authorName.isEmpty ? row.sourceTitle : row.authorName, words))
                        .font(.system(.subheadline, design: .serif).weight(.semibold))
                        .lineLimit(1)
                    Text(Self.marked(row.sourceTitle, words))
                        .font(.system(.subheadline, design: .serif))
                        .foregroundStyle(Color(Broadsheet.ink2))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text((row.postedAt ?? row.publishedAt).formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))
                        .font(.system(.footnote, design: .serif))
                        .foregroundStyle(Color(Broadsheet.ink2))
                        .lineLimit(1)
                }
                if let title = row.contentWarning?.coversText == true ? nil : row.title, !title.isEmpty {
                    Text(Self.marked(title, words))
                        .font(.system(.headline, design: .serif))
                        .lineLimit(2)
                }
                let text = Self.excerpt(of: row, words: words)
                if !text.isEmpty {
                    Text(Self.marked(text, words))
                        .font(.system(.body, design: .serif))
                        .lineLimit(3)
                }
            }
        }
        .foregroundStyle(Color(Broadsheet.ink))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// The row's text on one line, starting a little before the first
    /// match when that is far in, else its link card title or quoted post.
    static func excerpt(of row: TimelineRow, words: [String]) -> String {
        // A covered post is found by its words, and still doesn't show them.
        if row.contentWarning?.coversText == true { return row.shownBody.replacing("\n\n", with: ". ") }
        return excerpt(of: [row.body, row.linkCard?.title, row.quote?.body, row.translation?.answer?.title,
                     row.translation?.answer?.body, row.quoteTranslation?.answer?.body].compactMap { $0 }, words: words)
    }

    /// The first of `texts` with a match, or the first, as `excerpt(of:words:)`.
    static func excerpt(of texts: [String], words: [String]) -> String {
        let candidates = texts.filter { !$0.isEmpty }
        let text = (candidates.first { text in words.contains { firstMatch(of: $0, in: text) != nil } } ?? candidates.first ?? "")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard let match = words.compactMap({ firstMatch(of: $0, in: text) }).min(by: { $0.lowerBound < $1.lowerBound }),
              text.distance(from: text.startIndex, to: match.lowerBound) > 90
        else { return text }
        let start = text.index(match.lowerBound, offsetBy: -40)
        let wordStart = text[start..<match.lowerBound].firstIndex(of: " ").map { text.index(after: $0) } ?? start
        return "…" + text[wordStart...]
    }

    /// `text` with each of `words` in bold, matched as the search matches
    /// them, ignoring case and accents.
    static func marked(_ text: String, _ words: [String]) -> AttributedString {
        var marked = AttributedString(text)
        for word in words {
            var searchStart = text.startIndex
            while searchStart < text.endIndex, let found = firstMatch(of: word, in: text, from: searchStart) {
                if let range = Range<AttributedString.Index>(found, in: marked) {
                    marked[range].inlinePresentationIntent = .stronglyEmphasized
                }
                searchStart = found.upperBound
            }
        }
        return marked
    }

    /// The first place `word` appears in `text` as the search matches it:
    /// ignoring case and accents, and whole, so "cat" isn't found in
    /// "category". A leading `#` or `@` also requires a non-word boundary
    /// before it, outside a web address, so tags and handles don't match URL
    /// fragments, email addresses, or Mastodon instance domains.
    static func firstMatch(of word: String, in text: String, from start: String.Index? = nil) -> Range<String.Index>? {
        let first = word.unicodeScalars.first.map { isWordScalar($0) || $0 == "@" || $0 == "#" } ?? false
        let last = word.unicodeScalars.last.map(isWordScalar) ?? false
        var searchStart = start ?? text.startIndex
        while searchStart < text.endIndex,
              let found = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                     range: searchStart..<text.endIndex) {
            let before = found.lowerBound == text.startIndex ? nil : text.unicodeScalars[text.unicodeScalars.index(before: found.lowerBound)]
            let after = found.upperBound == text.endIndex ? nil : text.unicodeScalars[found.upperBound]
            let startsClean = !first || before.map { !isWordScalar($0) } ?? true
            let endsClean = !last || after.map { !isWordScalar($0) } ?? true
            if startsClean, endsClean, !TimelineFilter.isTagInAddress(word, in: text, at: found.lowerBound) { return found }
            searchStart = text.index(after: found.lowerBound)
        }
        return nil
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || scalar.properties.numericType != nil || scalar == "_"
    }
}

/// "Back to where you were", shown over the timeline after a Find result
/// until the reader scrolls on from it.
struct ReturnFromResultButton: View {
    let jumps: TimelineJumps

    var body: some View {
        if jumps.offersReturn {
            Button("Back to where you were", systemImage: "arrow.uturn.backward") {
                jumps.timeline?.returnFromResult()
            }
            .buttonStyle(InkPillStyle())
            .accessibilityIdentifier("find-back")
        }
    }
}

#if os(macOS)
/// Find's field in the window's toolbar: a hairline capsule on the bar.
/// A click in it opens Find as ⌘F does; Esc closes it.
struct FindField: View {
    let find: TimelineFind

    var body: some View {
        HStack(spacing: 6) {
            Button("Find in Timeline", systemImage: "magnifyingglass") { find.begin() }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(Color.paint(Broadsheet.ink2))
                .accessibilityIdentifier("find-button")
            FindEditor(find: find)
            if !find.query.isEmpty {
                Button("Clear", systemImage: "xmark") { find.query = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .imageScale(.small)
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
                    .accessibilityIdentifier("find-clear")
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(Color.paint(Broadsheet.ink))
        .padding(.horizontal, 10)
        .frame(height: 28)
        .overlay(Capsule(style: .circular).strokeBorder(Color.paint(Broadsheet.rule)).allowsHitTesting(false))
        .background {
            Color.clear.contentShape(Capsule(style: .circular)).onTapGesture { find.begin() }
        }
    }
}

/// Address the actual toolbar control in this window. SwiftUI's FocusState
/// could change without the toolbar ever receiving a field editor.
struct FindEditor: NSViewRepresentable {
    let find: TimelineFind

    func makeNSView(context: Context) -> Field {
        let field = Field(frame: .zero)
        field.find = find
        field.delegate = field
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.isEditable = true
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.font = .systemFont(ofSize: 13)
        field.textColor = Broadsheet.ink
        field.placeholderAttributedString = NSAttributedString(string: "Find in Timeline", attributes: [.foregroundColor: Broadsheet.ink2])
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setAccessibilityIdentifier("find-field")
        field.setAccessibilityLabel("Find in Timeline")
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        if (field.currentEditor()?.string ?? field.stringValue) != find.query {
            field.stringValue = find.query
        }
    }

    final class Field: NSTextField, NSTextFieldDelegate {
        weak var find: TimelineFind?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, let find else { return }
            find.field = self
            if find.isPresented { window.makeFirstResponder(self) }
        }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            (currentEditor() as? NSTextView)?.isAutomaticSpellingCorrectionEnabled = false
            if let find, !find.isPresented { find.isPresented = true }
            return true
        }

        func controlTextDidChange(_ notification: Notification) {
            find?.query = currentEditor()?.string ?? stringValue
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            if let find, find.isPresented, find.query.isEmpty { find.isPresented = false }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.cancelOperation(_:)): find?.cancel()
            case #selector(NSResponder.insertNewline(_:)): find?.submit()
            default: return false
            }
            return true
        }
    }
}
#endif
