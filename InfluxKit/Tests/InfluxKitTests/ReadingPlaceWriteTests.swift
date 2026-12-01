import Foundation
import GRDB
import Synchronization
import Testing
@testable import InfluxKit

@Suite struct ReadingPlaceWriteTests {
    @Test(arguments: [false, true])
    func aLockDuringTheFinalSaveRetriesWithTheOriginalKnowledge(remoteArrives: Bool) async throws {
        let store = try InfluxStore.inMemory()
        let first = Mutex(true)
        let (attempts, signal) = AsyncStream<Void>.makeStream()
        try await store.writer.write { db in
            db.add(function: DatabaseFunction("contended", argumentCount: 0) { _ in
                if first.withLock({ pending in defer { pending = false }; return pending }) {
                    signal.yield()
                    throw DatabaseError(resultCode: .SQLITE_BUSY, message: "contended")
                }
                return 0
            })
            try db.execute(sql: """
                CREATE TEMP TRIGGER busyPlace BEFORE INSERT ON readingPlace
                BEGIN SELECT contended(); END
                """)
        }

        let date = Date(timeIntervalSince1970: 100)
        let write = Task {
            defer { signal.finish() }
            return try await store.moveReadingPlace(viewID: "all", to: (date, "post:local"), knowing: .seen(nil))
        }
        for await _ in attempts { break }
        if remoteArrives {
            let remote = ReadingPlacePayload(viewID: "all", mergeKey: "post:remote", sortDate: date.addingTimeInterval(30),
                                             updatedAt: date, move: 1, device: "other")
            let record = SyncRecord(type: .readingPlace, key: "all", payload: try SyncCoding.encode(remote, for: .readingPlace))
            _ = try await store.mergeSyncRecords([FetchedSyncRecord(record: record, systemFields: Data())])
        }
        _ = try await write.value
        #expect(try await store.readingPlace(viewID: "all")?.mergeKey == (remoteArrives ? "post:remote" : "post:local"))
        let pending = try await store.pendingSyncChanges()
        #expect(pending.contains { $0.type == .readingPlace } == !remoteArrives)
    }
}
