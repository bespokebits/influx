import InfluxKit
import Testing
@testable import Influx

@Suite struct RowLayoutBatches {
    @Test func batchPreservesEachRowsGeometryAndOrder() async throws {
        let store = try InfluxStore.inMemory()
        try await SeedFeed.load(into: store, count: 90)
        let rows = try await store.rows()
        let environment = RowEnvironment(width: 390, scale: 3, dark: false, typography: Typography())
        for count in [0, 1, 16, 17, 33, 65] {
            let batch = Array(rows.prefix(count))
            let single = batch.map { RowLayout.geometry(for: $0, in: environment) }
            let together = await RowLayout.geometries(for: batch, in: environment)
            #expect(together == single)
        }
    }
}
