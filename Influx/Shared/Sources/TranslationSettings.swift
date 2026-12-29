#if INFLUX_TRANSLATION
import FoundationModels
import SwiftUI
import Translation
#if canImport(UIKit)
import UIKit
#endif

/// Cancellation is indistinguishable from a download that did not finish.
/// The retry stays available, and an old sheet cannot clear a newer offer.
struct LanguageDownload {
    var offer: String?
    var attempt: UUID?
    var configuration: TranslationSession.Configuration?

    mutating func begin(target: String) {
        guard let offer, configuration == nil else { return }
        attempt = UUID()
        configuration = .init(source: .init(identifier: offer), target: .init(identifier: target),
                              preferredStrategy: .lowLatency)
    }

    mutating func finish(installed: Bool) {
        attempt = nil
        configuration = nil
        if installed { offer = nil }
    }
}

struct TranslationSettings: View {
    @AppStorage("InfluxTranslate") private var enabled = false
    @AppStorage("InfluxTranslationTarget") private var target = TranslationPreferences.device
    @AppStorage("InfluxNeverTranslate") private var excluded = ""
    @AppStorage("InfluxMissingLanguage") private var missing = ""
    @State private var languages: [String] = []
    @State private var basic = false
    @State private var download = LanguageDownload()

    private var never: Set<String> { Set(excluded.split(separator: ",").map(String.init)) }

    private var deviceName: String {
        #if os(macOS)
        "Mac"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #endif
    }

    private var pickerLanguages: [String] {
        if languages.contains(target) { return languages }
        return (languages + [target]).sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
    }

    private func name(_ code: String) -> String {
        Locale.current.localizedString(forIdentifier: code) ?? code
    }

    private var neverLabel: String {
        never.isEmpty ? "None" : never.map(name).sorted().joined(separator: ", ")
    }

    @ViewBuilder private var neverOptions: some View {
        ForEach(languages, id: \.self) { code in
            Toggle(name(code), isOn: Binding(get: { never.contains(code) }, set: { include in
                var selection = never
                if include { selection.insert(code) } else { selection.remove(code) }
                excluded = selection.sorted().joined(separator: ",")
            }))
        }
    }

    var body: some View {
        Section {
            SectionLabel(title: "Translation").labelRow()
            FlatToggle(isOn: $enabled) { Text("Auto-translate posts") }
                .flatRow()
            if enabled {
                Picker("My language", selection: $target) {
                    ForEach(pickerLanguages, id: \.self) { code in Text(name(code)).tag(code) }
                }
                .pickerStyle(.menu)
                .tint(Color.paint(Broadsheet.ink2))
                .flatRow()
                #if os(macOS)
                HStack {
                    Text("Never translate")
                    Spacer()
                    Menu {
                        neverOptions
                    } label: {
                        Text(neverLabel)
                    }
                    .fixedSize()
                }
                .flatRow()
                #else
                Menu {
                    neverOptions
                } label: {
                    HStack(spacing: 4) {
                        Text("Never translate")
                            .foregroundStyle(Color.paint(Broadsheet.ink))
                        Spacer()
                        Text(neverLabel)
                            .foregroundStyle(Color.paint(Broadsheet.ink2))
                            .multilineTextAlignment(.trailing)
                            .fixedSize(horizontal: false, vertical: true)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                            .foregroundStyle(Color.paint(Broadsheet.ink2))
                            .accessibilityHidden(true)
                    }
                }
                .menuActionDismissBehavior(.disabled)
                .flatRow()
                #endif
                if let offer = download.offer {
                    Text("\(name(offer)) isn’t on this \(deviceName) yet.").flatNote()
                    Button("Download \(name(offer))") {
                        download.begin(target: target)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.paint(Broadsheet.ink))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    .disabled(download.configuration != nil)
                    .listRowSeparator(.hidden)
                } else if basic {
                    Text("This \(deviceName) still translates posts using the basic model.").flatNote()
                }
            }
        }
        .flatSection()
        .task(id: [target, excluded, missing, String(enabled)]) {
            download.offer = nil
            guard enabled else { return }
            #if DEBUG
            if let mode = UserDefaults.standard.string(forKey: "InfluxLanguageSample") {
                languages = ["en", "fr", "de", "it", "ja"]
                basic = mode == "basic"
                download.offer = mode == "missing" ? "fr" : nil
                return
            }
            #endif
            let snapshot = await Self.loadAvailability(target: target, missing: missing, never: never)
            guard !Task.isCancelled else { return }
            languages = snapshot.languages.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
            basic = !SystemLanguageModel.default.isAvailable
            download.offer = snapshot.offer
        }
        .translationTask(download.configuration, action: Self.downloadAction(
            attempt: download.attempt,
            offer: download.offer,
            target: target
        ) { attempt, installed in
            guard attempt == download.attempt else { return }
            download.finish(installed: installed)
            if installed {
                missing = ""
                TimelineController.translationSettingsChanged()
            }
        })
        .onChange(of: [target, excluded, String(enabled)]) {
            download.finish(installed: false)
            TimelineController.translationSettingsChanged()
        }
    }

    nonisolated private static func downloadAction(
        attempt: UUID?,
        offer: String?,
        target: String,
        finish: @escaping @MainActor @Sendable (UUID?, Bool) -> Void
    ) -> (TranslationSession) async -> Void {
        { session in
            do {
                try await session.prepareTranslation()
                try Task.checkCancellation()
                let installed: Bool
                if let offer {
                    installed = await isInstalled(from: offer, to: target)
                } else {
                    installed = true
                }
                await finish(attempt, installed)
            } catch {
                await finish(attempt, false)
            }
        }
    }

    @concurrent private static func loadAvailability(target: String, missing: String,
                                                     never: Set<String>) async -> (languages: [String], offer: String?) {
        let available = LanguageAvailability(preferredStrategy: .highFidelity)
        let installed = LanguageAvailability(preferredStrategy: .lowLatency)
        let high = await available.supportedLanguages
        let choices = await installed.supportedLanguages + high
        guard !Task.isCancelled else { return ([], nil) }
        let languages = Array(Set(choices.map { TranslationPreferences.language($0.minimalIdentifier) }))
        guard languages.contains(missing), missing != target, !never.contains(missing) else {
            return (languages, nil)
        }
        let from = Locale.Language(identifier: missing), to = Locale.Language(identifier: target)
        let highStatus = await available.status(from: from, to: to)
        let lowStatus = await installed.status(from: from, to: to)
        guard !Task.isCancelled else { return (languages, nil) }
        return (languages, highStatus != .installed && lowStatus == .supported ? missing : nil)
    }

    @concurrent private static func isInstalled(from source: String, to target: String) async -> Bool {
        let from = Locale.Language(identifier: source), to = Locale.Language(identifier: target)
        let high = await LanguageAvailability(preferredStrategy: .highFidelity).status(from: from, to: to)
        let low = await LanguageAvailability(preferredStrategy: .lowLatency).status(from: from, to: to)
        return high == .installed || low == .installed
    }
}
#endif
