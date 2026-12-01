import Foundation
import Testing
@testable import InfluxSync

@Test func checkpointsWaitForRejectedReportsAndDirectFetchesRetryFromTheirOwnToken() {
    var delivery = SyncDelivery<Int>()
    var stored: [Int] = []
    var checkpoints: [Data] = []
    var writable = false
    func receive(_ value: Int?, engine: Bool) -> Bool {
        delivery.receive(value, fromEngine: engine, apply: {
            guard writable else { return false }
            stored.append($0)
            return true
        }, save: { checkpoints.append($0); return true })
    }
    #expect(!receive(1, engine: true))
    delivery.saveCheckpoint(Data([1])) { checkpoints.append($0); return true }
    #expect(!receive(2, engine: true))
    delivery.saveCheckpoint(Data([2])) { checkpoints.append($0); return true }
    #expect(!receive(3, engine: false))
    #expect(checkpoints.isEmpty)
    writable = true
    #expect(receive(nil, engine: false))
    #expect(stored == [1, 2])
    #expect(checkpoints == [Data([2])])
    #expect(receive(3, engine: false))
    #expect(stored == [1, 2, 3])
}

@Test func aZoneResetDiscardsBufferedReportsAndCheckpointsFromThePreviousZone() {
    var delivery = SyncDelivery<Int>()
    let previous = delivery.generation
    let first = delivery.receive(1, fromEngine: true, apply: { _ in false }, save: { _ in true })
    #expect(!first)
    delivery.saveCheckpoint(Data([1])) { _ in Issue.record("Saved before the report"); return true }
    delivery.reset()
    #expect(delivery.generation != previous)
    var applied: [Int] = []
    let kept = delivery.receive(2, fromEngine: true, apply: { applied.append($0); return true },
                                save: { _ in Issue.record("Saved a checkpoint from the old zone"); return true })
    #expect(kept)
    #expect(applied == [2])
}

@Test func aFailedCheckpointWriteRetriesEvenWhenNoNewReportsArrive() {
    var delivery = SyncDelivery<Int>()
    let checkpoint = Data([42])
    delivery.saveCheckpoint(checkpoint) { _ in false }
    var saved: [Data] = []
    for _ in 0..<2 {
        _ = delivery.receive(nil, fromEngine: false, apply: { _ in true }, save: {
            saved.append($0)
            return true
        })
    }
    #expect(saved == [checkpoint])
}
