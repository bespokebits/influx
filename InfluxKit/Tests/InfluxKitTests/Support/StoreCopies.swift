import Foundation
import GRDB
@testable import InfluxKit

/// Stores that take long to fill. Each is filled once, and every test that
/// asks gets a copy of its own to change.
struct StoreCopies {
    private let filled: Task<InfluxStore, any Error>

    init(_ fill: @escaping @Sendable () async throws -> InfluxStore) {
        filled = Task(operation: fill)
    }

    func copy() async throws -> InfluxStore {
        let store = try InfluxStore.inMemory()
        try await filled.value.writer.backup(to: store.writer)
        return store
    }
}
