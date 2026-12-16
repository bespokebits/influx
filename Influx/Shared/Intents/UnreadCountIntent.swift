import AppIntents
import Foundation
import InfluxKit

/// Use the running app's library, including on a background launch. Never
/// open a second store or start a refresh to answer a Shortcut.
@MainActor
enum ShortcutLibrary {
    static weak var store: InfluxStore?

    enum Unavailable: LocalizedError {
        case view

        var errorDescription: String? {
            "Open Influx and choose an available saved view in Shortcuts."
        }
    }

    static func read<T: Sendable>(_ query: @Sendable (InfluxStore) async throws -> T) async throws -> T {
        guard let current = store else { throw Unavailable.view }
        do {
            let result = try await query(current)
            guard current === store else { throw Unavailable.view }
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Database errors may name files, queries or sources.
            throw Unavailable.view
        }
    }
}

struct SavedViewEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Saved View"
    static let defaultQuery = SavedViewQuery()

    let id: String
    let name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }
}

struct SavedViewQuery: EntityQuery {
    static let allowedExecutionTargets: IntentExecutionTargets = .main

    func suggestedEntities() async throws -> [SavedViewEntity] {
        try await ShortcutLibrary.read { store in
            try await store.savedViews().compactMap { view in
                guard !SavedView.isBuiltIn(view.id) else { return nil }
                return SavedViewEntity(id: view.id, name: view.name)
            }
        }
    }

    func entities(for identifiers: [String]) async throws -> [SavedViewEntity] {
        let views = try await suggestedEntities()
        return identifiers.compactMap { id in views.first { $0.id == id } }
    }
}

struct UnreadCountIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Unread Count"
    static let description = IntentDescription(
        "Count cached rows after the saved view’s last-read marker. A view without a marker returns zero."
    )
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    static let allowedExecutionTargets: IntentExecutionTargets = .main
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Saved View")
    var view: SavedViewEntity

    func perform() async throws -> some IntentResult & ReturnsValue<Int> {
        let id = view.id
        let count = try await ShortcutLibrary.read { store in
            guard let count = try await store.unreadCount(inSavedView: id) else {
                throw ShortcutLibrary.Unavailable.view
            }
            return count
        }
        return .result(value: count)
    }
}
