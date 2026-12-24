import InfluxKit
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct ViewSettingsScreen: View {
    let store: InfluxStore
    @State private var text = ""
    @State private var review: ViewSettingsReview?
    @State private var busy = false
    @State private var message: String?
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool

    var body: some View {
        Form {
            if let review {
                preview(review)
            } else {
                document
            }
            if let message {
                Section {
                    Text(message).foregroundStyle(.secondary)
                        .accessibilityIdentifier("transfer-message")
                }
            }
        }
        .formStyle(.grouped)
        .flatButtons()
        .navigationTitle(review == nil ? "Transfer Views & Filters" : "Review Import")
        .disabled(busy)
        .overlay { if busy { ProgressView() } }
        .toolbar {
            if review != nil {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Edit") { review = nil }
                        .buttonStyle(BarButtonStyle())
                        .disabled(busy)
                }
                .sharedBackgroundVisibility(.hidden)
            }
            ToolbarItem(placement: .confirmationAction) {
                if let review {
                    Button("Import") {
                        perform {
                            try await store.applyViewSettings(review)
                            dismiss()
                        }
                    }
                    .buttonStyle(BarButtonStyle(confirms: true))
                    .accessibilityIdentifier("transfer-apply")
                    .disabled(busy || review.isEmpty)
                } else {
                    Button("Review") {
                        let input = text
                        perform { review = try await store.reviewViewSettings(input) }
                    }
                    .buttonStyle(BarButtonStyle(confirms: true))
                    .accessibilityIdentifier("transfer-review")
                    .disabled(busy || text.isEmpty)
                }
            }
            .sharedBackgroundVisibility(.hidden)
        }
    }

    @ViewBuilder private var document: some View {
        Section {
            if text.isEmpty {
                Button("Load Current Settings", systemImage: "square.and.arrow.up") {
                    perform { text = try await store.exportViewSettings() }
                }
                .accessibilityIdentifier("transfer-export")
            } else {
                Button("Copy Document", systemImage: "doc.on.doc") {
                    #if os(iOS)
                    UIPasteboard.general.string = text
                    #else
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    #endif
                    message = "Copied to the clipboard."
                }
                .accessibilityIdentifier("transfer-copy")
            }
        } footer: {
            Text("The document includes view names, filter patterns and source fingerprints. Share it only with people you trust.")
        }
        Section {
            TextEditor(text: $text)
                .font(.body.monospaced())
                .frame(minHeight: 180)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .focused($editing)
                .accessibilityLabel("Settings document")
                .accessibilityIdentifier("transfer-document")
                .onChange(of: text) { message = nil }
        } header: {
            Text("Settings document")
        } footer: {
            Text("Paste a document here, then choose Review. Nothing changes until you import.")
        }
    }

    @ViewBuilder private func preview(_ plan: ViewSettingsReview) -> some View {
        Section {
            if plan.isEmpty {
                Text("There are no new views or filters to import.")
            } else {
                Text("Existing views stay in place. New views are added as copies. Only sources already on this device can be included.")
                LabeledContent("New views", value: String(plan.views.count))
                LabeledContent("New filters", value: String(plan.filters.count))
            }
        }
        ForEach(plan.views) { view in
            Section {
                if view.sourceTitles.isEmpty {
                    Text("No sources on this device match this view. It will start empty.")
                } else {
                    Text(view.sourceTitles.joined(separator: ", "))
                }
                if view.missing > 0 {
                    LabeledContent("Missing sources to skip", value: String(view.missing))
                }
                filters(plan, in: view.id)
            } header: {
                Text(view.name)
            }
        }
        Section("Every view") { filters(plan, in: nil) }
        Section("All only") { filters(plan, in: SavedView.allID) }
        Section("Bookmarks only") { filters(plan, in: SavedView.bookmarksID) }
    }

    private func filters(_ plan: ViewSettingsReview, in viewID: String?) -> some View {
        ForEach(plan.filters.filter { $0.viewID == viewID }) { filter in
            VStack(alignment: .leading) {
                Text(filter.pattern).font(filter.match == .regex ? .body.monospaced() : .body)
                HStack {
                    Text(filter.match == .regex ? "Regular expression" : "Keyword")
                    Text(filter.isEnabled ? "On" : "Off")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        editing = false
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                try await operation()
            } catch ViewSettingsError.changedSinceReview {
                review = nil
                message = "Your sources, views or filters changed. Review the document again."
            } catch ViewSettingsError.tooLarge {
                message = "These settings exceed the transfer limit. Use a smaller document."
            } catch ViewSettingsError.invalidDocument {
                message = "Check the document format, view names and filter patterns."
            } catch {
                message = "Couldn’t transfer settings. Try again."
            }
        }
    }
}
