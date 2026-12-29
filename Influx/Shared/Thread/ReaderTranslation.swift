import InfluxKit
import SwiftUI

/// A reply or a quote has its own choice. Only items with an exact store
/// match can persist an answer. Thread-only replies remain transient.
struct ReaderTranslation<Words: View>: View {
    let input: TranslatedText
    var owner: Item?
    var store: InfluxStore?
    var quote = false
    @ViewBuilder var words: (TranslatedText, String?) -> Words
    @State private var value: ReadingTranslation?
    @State private var requested = false
    @State private var loaded: Request?
    @State private var pending: Request?
    @AppStorage("InfluxTranslate") private var enabled = false
    @AppStorage("InfluxTranslationTarget") private var target = TranslationPreferences.device
    @AppStorage("InfluxNeverTranslate") private var excluded = ""

    private struct Request: Hashable {
        let input: TranslatedText
        let id: Int64?
        let target: String
        let excluded: String
        let enabled: Bool
    }

    @ViewBuilder var body: some View {
        if let preferences = TranslationPreferences.current {
            let request = Request(input: input, id: owner?.id, target: target, excluded: excluded, enabled: enabled)
            VStack(alignment: .leading, spacing: 0) {
                if loaded == request {
                    if let label = value?.label, let action = value?.action {
                        words(value?.shown ?? input, value?.language)
                            .accessibilityAction(named: Text(action)) { toggle() }
                        Button(action: toggle) {
                            Text(label).underline().font(.caption)
                                .foregroundStyle(Color.paint(Broadsheet.ink2))
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(action)
                    } else {
                        words(input, value?.language)
                    }
                } else {
                    // Do not flash the original while reading a saved answer.
                    words(input, nil).hidden()
                }
            }
            .task(id: request) {
                requested = false
                loaded = nil
                pending = nil
                value = nil
                await load(request, preferences: preferences)
            }
            .task(id: requested) {
                guard requested, loaded == request, pending != request, let value, value.answer == nil else { return }
                await resolve(value, request: request, automatic: false)
            }
        } else {
            words(input, nil)
        }
    }

    private func toggle() {
        guard var current = value else { return }
        if current.answer == nil {
            requested = true
        } else {
            current.mode = current.mode == .translated ? .original : .translated
            value = current
        }
    }

    private func storedRow() async -> TimelineRow? {
        guard let owner, owner.id != nil, let store, let row = try? await store.translationRow(for: owner),
              row.translationInput(quote: quote) == input else { return nil }
        return row
    }

    private func load(_ request: Request, preferences: TranslationPreferences) async {
        let detected = await Task.detached { preferences.candidate(request.input) }.value
        guard !Task.isCancelled else { return }
        guard let detected else { loaded = request; return }
        let row = await storedRow()
        if let row, let cached = try? await store?.translations(for: [row], target: preferences.target)[row.id]?[quote] {
            if !Task.isCancelled { value = cached; loaded = request }
            return
        }
        guard !Task.isCancelled else { return }
        value = detected
        loaded = request
        await resolve(detected, request: request, automatic: true, row: row)
    }

    private func resolve(_ detected: ReadingTranslation, request: Request, automatic: Bool, row: TimelineRow? = nil) async {
        guard let engine = PostTranslator.live else { return }
        pending = request
        let answer = try? await engine.resolve(detected, input: request.input)
        guard !Task.isCancelled, loaded == request else { return }
        if let answer {
            let destination = automatic ? row : await storedRow()
            if let destination { try? await store?.saveTranslations([(destination, quote, answer)]) }
            guard !Task.isCancelled, loaded == request else { return }
            if automatic && !requested {
                value?.answer = answer.answer
            } else {
                value = answer
            }
        }
        pending = nil
        requested = false
    }
}

extension Text {
    static func spoken(_ body: String, language: String?) -> Text {
        var text = AttributedString(body)
        text.languageIdentifier = language
        return Text(text)
    }
}
