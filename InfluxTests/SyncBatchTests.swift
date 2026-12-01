import CloudKit
import Foundation
import InfluxKit
import Testing
@testable import InfluxSync

@Suite struct SyncBatchTests {
    private func batch(type: SyncRecordType) throws -> Batch {
        let json = """
        {"save":[{"name":"here","type":"\(type.rawValue)","key":"all","payload":"","version":1}],"delete":["old"]}
        """
        return try JSONDecoder().decode(Batch.self, from: Data(json.utf8))
    }

    @Test func aPendingReadingPlaceGoesBeforeTheEngineFetch() throws {
        #expect(try batch(type: .readingPlace).requests == [.send, .fetch])
        #expect(try batch(type: .setting).requests == [.fetch, .send])
    }

    @Test func onlyTheCurrentOutboxOperationCanBeSent() throws {
        let zone = CKRecordZone.ID(zoneName: "Feed")
        let here = CKRecord.ID(recordName: "here", zoneID: zone)
        let old = CKRecord.ID(recordName: "old", zoneID: zone)
        let gone = CKRecord.ID(recordName: "gone", zoneID: zone)
        let pending: [CKSyncEngine.PendingRecordZoneChange] = [
            .deleteRecord(gone), .deleteRecord(here), .saveRecord(old), .deleteRecord(old), .saveRecord(here)
        ]
        let batch = try batch(type: .readingPlace)
        #expect(batch.eligibleChanges(in: zone, pending: pending) == [.saveRecord(here), .deleteRecord(old)])
        #expect(batch.eligibleChanges(in: zone, pending: [.deleteRecord(here)]).isEmpty)
    }
}
