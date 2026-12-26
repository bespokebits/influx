import Foundation
import GRDB
import Synchronization
import Testing
@testable import InfluxKit

@Suite struct PreviewPlaceTimingTests {
    typealias Timing = PreviewPlaceTiming

    @Test func storeBuildCannotMeasure() {
        #expect(Timing.enabled(bundleID: "dev.bespokebits.influx.preview"))
        #expect(!Timing.enabled(bundleID: "dev.bespokebits.influx"))
        #expect(!Timing.enabled(bundleID: "dev.bespokebits.influx.dev"))
        #expect(!Timing.enabled(bundleID: nil))
        #expect(Timing.shared == nil)
    }

    private final class Device: Sendable {
        final class State: Sendable {
            let tick = Mutex(10.0)
            let samples = Mutex<[Timing.Sample]>([])
            let asleep = Mutex(0.0)
        }
        let state = State()
        let timing: Timing

        init(offset: Double = 0) {
            let state = self.state
            timing = Timing(now: {
                let time = state.tick.withLock { $0 }
                return .init(uptime: time, continuous: time + state.asleep.withLock { $0 }, date: Date(timeIntervalSince1970: time + offset))
            }, save: { sample in state.samples.withLock { $0.append(sample) } })
            timing.start(.mac)
            timing.network(true)
            state.tick.withLock { $0 = 11 }
            timing.calibrate(sent: 10.8, modified: Date(timeIntervalSince1970: 100.9))
            state.tick.withLock { $0 = 12 }
        }

        func advance(_ seconds: Double) { state.tick.withLock { $0 += seconds } }
        var kept: [Timing.Sample] { state.samples.withLock { $0 } }
    }

    @Test(arguments: [true, false])
    func firstCommitWinsEvenWhenTheOtherCarrierRepeats(premiumFirst: Bool) async throws {
        let sender = Device(offset: 3600), receiver = Device(offset: -60)
        let a = try InfluxStore.inMemory(timing: sender.timing)
        let b = try InfluxStore.inMemory(timing: receiver.timing)
        let row = Date(timeIntervalSince1970: 1)
        _ = try await a.startSyncServiceCarrier(server: "https://example.com", readerID: "sample", keyID: "key")
        _ = try await b.startSyncServiceCarrier(server: "https://example.com", readerID: "sample", keyID: "key")
        // The move date can precede the commit by an arbitrary amount.
        try await a.moveReadingPlace(viewID: "all", to: (row, "story"), at: row)
        sender.advance(0.4)
        let name = SyncRecord.name(type: .readingPlace, key: "all")
        let cloud = try #require(try await a.syncRecordToSend(named: name)).record
        let service = try #require(try await a.syncServiceOutgoing().saving.first).record
        #expect(!String(decoding: service.payload, as: UTF8.self).contains("preview"))
        #expect(service.payload != cloud.payload)
        let iCloud = FetchedSyncRecord(record: cloud, systemFields: Data([1]))
        let premium = FetchedSyncRecord(record: service, systemFields: Data([2]))
        receiver.advance(1.5)
        receiver.timing.setOnScreen(false)
        if premiumFirst {
            _ = try await b.mergeSyncServiceRecords([premium], deletions: [], cursor: nil)
            #expect(receiver.kept.isEmpty)
        } else {
            _ = try await b.mergeSyncRecords([iCloud])
        }
        receiver.timing.setOnScreen(true)
        receiver.advance(3)
        _ = try await b.mergeSyncRecords([iCloud, iCloud])
        _ = try await b.mergeSyncServiceRecords([premium], deletions: [], cursor: nil)
        let sample = try #require(receiver.kept.first)
        #expect(receiver.kept.count == 1)
        #expect(sample.way == (premiumFirst ? .premium : .iCloud))
        #expect(!sample.inView)
        #expect(abs(sample.seconds - 1.5) < 0.001)
        #expect(sample.device == .mac)
        let data = try JSONEncoder().encode(sample)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["seconds", "way", "inView", "device", "day"])
    }
}

extension PreviewPlaceTimingTests {
    private func arrive(_ receiver: Device, start: Double = 102, error: Double = 0.1, key: Int = 1) {
        receiver.timing.received(key, from: .iCloud, applied: true, date: Date(timeIntervalSince1970: 0),
                                 correction: .init(previewOffset: start, previewError: error))
    }

    @Test func clockErrorFromBothEndsMustFitAndFutureDatesAreRejected() {
        let receiver = Device()
        receiver.advance(0.2)
        arrive(receiver) // 200 ms plus rounding and drift exceeds the duration.
        arrive(receiver, start: 103, key: 2)
        arrive(receiver, error: -1, key: 3)
        arrive(receiver, start: 99, key: 4) // Predates the session.
        #expect(receiver.kept.isEmpty)
        arrive(receiver, error: 0.02, key: 5)
        #expect(receiver.kept.count == 1)
    }

    @Test func interruptionsAndResumeAreNotDeliveryTime() {
        for interruption in 0...5 {
            let receiver = Device()
            receiver.advance(1)
            switch interruption {
            case 0:
                receiver.timing.network(false)
                receiver.timing.network(true)
            case 1:
                receiver.state.asleep.withLock { $0 = 300 }
            case 2:
                receiver.advance(300)
            case 3:
                receiver.timing.start(.iPad)
                receiver.timing.setOnScreen(false)
                receiver.timing.setOnScreen(true)
            case 4:
                receiver.timing.syncFailed(true)
                receiver.timing.syncFailed(false)
            default:
                receiver.timing.check(interrupted: true)
            }
            receiver.advance(1)
            arrive(receiver)
            #expect(receiver.kept.isEmpty)
        }
    }

    @Test func aRunningHiddenMacCanTakeMinutesButCalibrationExpires() {
        let receiver = Device()
        receiver.timing.setOnScreen(false)
        for _ in 0..<60 {
            receiver.advance(5)
            receiver.timing.check()
        }
        arrive(receiver)
        #expect(receiver.kept.first?.seconds == 300)
        for _ in 0..<301 {
            receiver.advance(5)
            receiver.timing.check()
        }
        arrive(receiver, start: 1905, key: 2)
        #expect(receiver.kept.count == 1)
    }

    @Test func interruptedSenderOmitsTimingAndAnUncalibratedReceiverSkipsIt() {
        let sender = Device()
        let date = Date(timeIntervalSince1970: 2)
        let place = ReadingPlace(viewID: "all", mergeKey: "story", sortDate: date, updatedAt: date)
        sender.timing.committed(Timing.key(place))
        #expect(sender.timing.correction(for: place, relativeTo: date) != nil)
        sender.timing.network(false)
        sender.timing.network(true)
        #expect(sender.timing.correction(for: place, relativeTo: date) == nil)
        let receiver = Device()
        receiver.state.asleep.withLock { $0 = 300 }
        receiver.timing.check()
        receiver.advance(5)
        receiver.timing.calibrate(sent: 12, modified: date) // Too long.
        arrive(receiver, start: 104)
        #expect(receiver.kept.isEmpty)
    }

    @Test func summaryHasFourGroupsAndKeepsOnlyTheLatestThreeHundred() {
        let rows = (1...310).map {
            Timing.Sample(seconds: Double($0), way: .iCloud, inView: true, device: .iPhone, day: 1)
        }
        let kept = Timing.History.keeping(rows)
        #expect(kept.count == 300)
        #expect(kept.first?.seconds == 11)
        let report = Timing.summary(Array(rows.prefix(10)) + [
            .init(seconds: 0.25, way: .premium, inView: false, device: .mac, day: 2)
        ])
        #expect(report.contains("iCloud · In view · 10 samples"))
        #expect(report.contains("Median 5.50 s · Slowest tenth from 9.00 s · Slowest 10.00 s"))
        #expect(report.contains("iCloud · Hidden · 0 samples"))
        #expect(report.contains("Premium · In view · 0 samples"))
        #expect(report.contains("Premium · Hidden · 1 sample"))
        #expect(report.contains("Median 0.25 s"))
    }
}

extension PreviewPlaceTimingTests {
    @Test func onlyTheFinalCommittedPlaceCountsAndBadMetadataDoesNotBlockSync() async throws {
        let receiver = Device()
        let store = try InfluxStore.inMemory(timing: receiver.timing)
        func record(_ move: Int, timing: String = "0.1") -> FetchedSyncRecord {
            let data = Data("""
                {"viewID":"all","mergeKey":"post:\(move)","sortDate":1,"updatedAt":-978307098,
                 "move":\(move),"device":"another","previewOffset":0,"previewError":\(timing)}
                """.utf8)
            return .init(record: SyncRecord(type: .readingPlace, key: "all", payload: data), systemFields: Data())
        }
        receiver.advance(1)
        let first = record(1)
        enum Cancel: Error { case write }
        do {
            try await store.writer.write { db in
                _ = try SyncWork.merge([first], deletions: [], db, at: Date(), previewsPremium: false, timing: receiver.timing)
                throw Cancel.write
            }
        } catch Cancel.write {}
        #expect(receiver.kept.isEmpty)
        _ = try await store.mergeSyncRecords([first, record(2)])
        #expect(receiver.kept.count == 1)
        _ = try await store.mergeSyncRecords([record(3, timing: "false")])
        #expect(try await store.readingPlace(viewID: "all")?.move == 3)
        #expect(receiver.kept.count == 1)
    }
}
