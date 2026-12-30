import Foundation
import InfluxKit
#if INFLUX_TRANSLATION
import NaturalLanguage
import Translation
#endif

struct TranslationPreferences: Equatable, Sendable {
    var target: String
    var never: Set<String> = []

    static var device: String {
        language(Locale.preferredLanguages.first ?? Locale.current.identifier)
    }

    static func language(_ identifier: String) -> String {
        let language = Locale.Language(identifier: identifier)
        if language.languageCode?.identifier == "zh" {
            return language.script?.identifier == "Hant" ? "zh-Hant" : "zh-Hans"
        }
        return language.languageCode?.identifier ?? identifier
    }

    static var current: Self? {
        #if INFLUX_TRANSLATION
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "InfluxTranslate") else { return nil }
        let excluded = defaults.string(forKey: "InfluxNeverTranslate") ?? ""
        return Self(target: Self.language(defaults.string(forKey: "InfluxTranslationTarget") ?? device),
                    never: Set(excluded.split(separator: ",").map(String.init)))
        #else
        return nil
        #endif
    }

    func candidate(_ input: TranslatedText) -> ReadingTranslation? {
        guard let source = Self.language(of: input), source != target, !never.contains(source) else { return nil }
        return ReadingTranslation(source: source, target: target)
    }

    /// The language a post is written in, or nil when that isn't certain.
    static func language(of input: TranslatedText) -> String? {
        #if INFLUX_TRANSLATION
        let text = [input.title, input.body].compactMap { $0 }.joined(separator: "\n")
        guard text.unicodeScalars.lazy.filter({ $0.properties.isAlphabetic }).prefix(5).count == 5 else { return nil }
        // Handles, snippets and addresses alone are not language evidence.
        if text.contains("@") || text.contains("#") || text.contains("`") || text.contains("://") || !input.links.isEmpty {
            guard let body = TranslationGuard(input.body, links: input.links),
                  let title = TranslationGuard(input.title ?? "") else { return nil }
            let prose = title.masked + " " + body.masked
            guard prose.unicodeScalars.lazy.filter({ $0.properties.isAlphabetic }).prefix(5).count == 5 else { return nil }
        }
        let detector = NLLanguageRecognizer()
        detector.processString(text)
        guard let detected = detector.dominantLanguage, detected != .undetermined,
              let score = detector.languageHypotheses(withMaximum: 3)[detected], score >= 0.8 else { return nil }
        return language(detected.rawValue)
        #else
        return nil
        #endif
    }
}

extension ReadingTranslation {
    var credit: String {
        "Translated from " + (Locale.current.localizedString(forIdentifier: source) ?? source)
    }

    var label: String? {
        switch mode {
        case .waiting: "Translate"
        case .translated: credit
        case .original: "Show translation"
        case .rejected: nil
        }
    }

    var action: String? { mode == .translated ? "Show original" : label }
}

extension TimelineRow {
    /// A waiting row may gain a searchable answer without changing either
    /// the words or the tap targets its bitmap presents.
    func hasSamePresentation(as other: TimelineRow) -> Bool {
        func same(_ a: ReadingTranslation?, _ b: ReadingTranslation?) -> Bool {
            if a == nil && b == nil { return true }
            return a?.mode == b?.mode && a?.source == b?.source && a?.shown == b?.shown
        }
        return same(translation, other.translation) && same(quoteTranslation, other.quoteTranslation)
    }
}

protocol PostTranslationEngine: Sendable {
    func translate(_ text: String, from source: String, to target: String) async throws -> String
}

enum TranslationFailure: Error { case missing, unsupported, unsafe }

#if INFLUX_TRANSLATION
struct InstalledTranslation: PostTranslationEngine {
    @concurrent func translate(_ text: String, from source: String, to target: String) async throws -> String {
        let from = Locale.Language(identifier: source), to = Locale.Language(identifier: target)
        var supported = false
        var lastError: Error?
        for strategy: TranslationSession.Strategy in [.highFidelity, .lowLatency] {
            let availability = LanguageAvailability(preferredStrategy: strategy)
            let status = await availability.status(from: from, to: to)
            try Task.checkCancellation()
            if status == .supported { supported = true }
            guard status == .installed else { continue }
            let session = TranslationSession(installedSource: from, target: to, preferredStrategy: strategy)
            guard !session.canRequestDownloads else { continue }
            do {
                return try await session.translate(text).targetText
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        if let lastError { throw lastError }
        throw supported ? TranslationFailure.missing : TranslationFailure.unsupported
    }
}
#endif

struct PostTranslator: Sendable {
    let engine: any PostTranslationEngine

    static var live: Self? {
        #if INFLUX_TRANSLATION
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "InfluxMixedLanguages") || UserDefaults.standard.bool(forKey: "InfluxTranslationSample") {
            return Self(engine: SampleTranslation())
        }
        #endif
        return Self(engine: InstalledTranslation())
        #else
        return nil
        #endif
    }

    /// A failed or interrupted call can be retried. A completed but unsafe
    /// answer is remembered as a refusal, so it is never offered again.
    @concurrent func resolve(_ value: ReadingTranslation, input: TranslatedText) async throws -> ReadingTranslation {
        var result = value
        func part(_ text: String, links: [Item.Link] = []) async throws -> TranslatedText {
            try Task.checkCancellation()
            if text.isEmpty { return TranslatedText(body: "") }
            guard let protected = TranslationGuard(text, links: links) else { throw TranslationFailure.unsafe }
            let output = try await engine.translate(protected.masked, from: value.source, to: value.target)
            try Task.checkCancellation()
            guard let answer = protected.restored(output) else { throw TranslationFailure.unsafe }
            return answer
        }
        do {
            var answer = try await part(input.body, links: input.links)
            if let title = input.title { answer.title = try await part(title).body }
            guard answer.body != input.body || answer.title != input.title,
                  answer.body.utf16.count <= TimelineRow.bodyLimit,
                  answer.body.lazy.filter({ $0.isNewline }).prefix(TimelineRow.bodyLineLimit).count < TimelineRow.bodyLineLimit,
                  (answer.title?.utf16.count ?? 0) <= TimelineRow.titleLimit,
                  answer.title?.contains(where: { $0.isNewline }) != true else { throw TranslationFailure.unsafe }
            result.answer = answer
            result.mode = .translated
        } catch TranslationFailure.unsafe {
            result.mode = .rejected
        } catch TranslationFailure.unsupported {
            result.mode = .rejected
        } catch TranslationFailure.missing {
            UserDefaults.standard.set(value.source, forKey: "InfluxMissingLanguage")
            throw TranslationFailure.missing
        }
        return result
    }

    /// What every timeline has found, so opening another view, or the same
    /// one again, doesn't look twice.
    static let languages = PostLanguages(detect: TranslationPreferences.language(of:))

    /// Classify before measuring, independently of the much slower engine,
    /// and only near the reader (`PostLanguages`).
    @concurrent static func project(_ rows: [TimelineRow], store: InfluxStore, preferences: TranslationPreferences,
                                    previous: [TimelineRow] = [], reader: String? = nil,
                                    languages: PostLanguages = Self.languages) async -> [TimelineRow] {
        let saved = (try? await store.translations(for: rows, target: preferences.target)) ?? [:]
        return languages.offers(in: rows, saved: saved, previous: previous, reader: reader,
                                target: preferences.target, never: preferences.never)
    }

    /// Looks further than the timeline waited for, once it shows.
    @concurrent static func lookAhead(in rows: [TimelineRow], reader: String?, preferences: TranslationPreferences,
                                      languages: PostLanguages = Self.languages) async -> Bool {
        languages.lookAhead(in: rows, reader: reader, target: preferences.target, never: preferences.never)
    }
}

#if DEBUG
struct SampleTranslation: PostTranslationEngine {
    func translate(_ text: String, from source: String, to target: String) async throws -> String {
        try await Task.sleep(for: .milliseconds(30))
        switch source {
        case "ja": return "Heavy rain has pushed the fireworks back to next week."
        case "de": return "The strike is off. All trains are running on schedule."
        case "es": return "I asked it to find the bug. It even wrote the test."
        default:
            if text.hasPrefix("Le retour") { return "The boats return to the river" }
            if text.hasPrefix("Le premier") {
                return Array(repeating: "The first ferry just left. You can hear its horn from the kitchen.",
                             count: text.components(separatedBy: "Le premier").count - 1).joined(separator: " ")
            }
            return "Have you tried it without an internet connection?"
        }
    }
}
#endif
