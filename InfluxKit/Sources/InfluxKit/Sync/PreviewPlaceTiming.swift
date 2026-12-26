import Foundation
import GRDB
import Synchronization

/// A passive observer. Both carriers commit on the same writer. Only the
/// private iCloud copy carries a clock correction, so even when Premium wins
/// we need a matching iCloud record. Coalesced or unmatched moves don't count.
public final class PreviewPlaceTiming: Sendable {
    public static let shared: PreviewPlaceTiming? = enabled(bundleID: Bundle.main.bundleIdentifier)
        ? PreviewPlaceTiming(now: { Tick() }, save: { History.append($0) }) : nil

    static func enabled(bundleID: String?) -> Bool { bundleID == "dev.bespokebits.influx.preview" }

    public enum Device: String, Codable, Sendable { case iPhone, iPad, mac }
    enum Way: String, Codable, Sendable, CaseIterable { case iCloud, premium = "Premium" }

    struct Sample: Codable, Sendable, Equatable {
        let seconds: Double
        let way: Way
        let inView: Bool
        let device: Device
        let day: Int
    }

    struct Tick: Sendable {
        private static let origin = ContinuousClock.now
        var uptime: Double
        var continuous: Double
        var date: Date

        init(uptime: Double = ProcessInfo.processInfo.systemUptime,
             continuous: Double? = nil, date: Date = Date()) {
            self.uptime = uptime
            self.continuous = continuous ?? (Self.origin.duration(to: .now) / .seconds(1))
            self.date = date
        }
    }

    /// Use a CloudKit save already being made. Its server modification time
    /// falls between handing over the record and receiving the acknowledgement.
    /// Allow half that interval, timestamp rounding and 100 ppm of clock drift.
    /// Wall time is only used for the day, never to measure elapsed time.
    private struct Calibration {
        let midpoint: Double
        let server: Date
        let radius: Double

        func estimate(_ uptime: Double) -> Estimate? {
            let age = uptime - midpoint
            guard abs(age) <= 1800 else { return nil }
            return Estimate(time: server.addingTimeInterval(age), error: radius + 0.001 + abs(age) * 0.0001)
        }
    }

    private struct Estimate {
        let time: Date
        let error: Double
    }

    /// Durations relative to the existing record date. Read independently
    /// of the sync payload so bad timing data cannot prevent a place merge.
    struct Correction: Codable, Sendable {
        let previewOffset: Double
        let previewError: Double
    }

    private struct Receipt {
        let end: Estimate
        let available: Double
        let way: Way
        let inView: Bool
        let device: Device
        let day: Int
    }

    private struct State {
        var device: Device?
        var inView = true
        var hasPath = false
        var failed = false
        var online: Bool { hasPath && !failed }
        var last: Tick?
        var availableSince = Double.infinity
        var clock: Calibration?
        var saves: [Int: Estimate] = [:]
        var receipts: [Int: Receipt] = [:]
        var seen: [Int] = []

        mutating func interrupt(at tick: Tick) {
            availableSince = online ? tick.uptime : .infinity
            saves.removeAll(keepingCapacity: true)
        }

        mutating func observe(_ tick: Tick) {
            defer { last = tick }
            guard let last else { return }
            let elapsed = tick.continuous - last.continuous
            // Uptime stops during sleep. The existing five-second poll
            // also gives us a heartbeat while a hidden Mac keeps running.
            if abs(elapsed - (tick.uptime - last.uptime)) > 0.05 {
                clock = nil
                interrupt(at: tick)
            } else if elapsed > 8 {
                interrupt(at: tick)
            }
        }
    }

    private let state = Mutex(State())
    private let now: @Sendable () -> Tick
    private let save: @Sendable (Sample) -> Void

    init(now: @escaping @Sendable () -> Tick, save: @escaping @Sendable (Sample) -> Void) {
        self.now = now
        self.save = save
    }

    public func start(_ device: Device) {
        state.withLock { $0.device = device }
    }

    public func network(_ satisfied: Bool) {
        state.withLock { state in
            let tick = now()
            state.observe(tick)
            guard state.hasPath != satisfied else { return }
            state.hasPath = satisfied
            state.interrupt(at: tick)
        }
    }

    public func syncFailed(_ failed: Bool) {
        state.withLock { state in
            let tick = now()
            state.observe(tick)
            state.failed = failed
            state.interrupt(at: tick)
        }
    }

    public func check(interrupted: Bool = false) {
        state.withLock { state in
            let tick = now()
            state.observe(tick)
            if interrupted { state.interrupt(at: tick) }
        }
    }

    public func setOnScreen(_ visible: Bool) {
        state.withLock { state in
            let tick = now()
            state.observe(tick)
            // A mobile background interval can include suspension even
            // with the display awake. Don't count catch-up on return.
            if visible && !state.inView && state.device != .mac { state.interrupt(at: tick) }
            state.inView = visible
        }
    }

    public func calibrate(sent: Double, modified: Date) {
        state.withLock { state in
            let tick = now()
            state.observe(tick)
            let trip = tick.uptime - sent
            guard sent >= state.availableSince, (0...4).contains(trip) else { return }
            let candidate = Calibration(midpoint: sent + trip / 2, server: modified, radius: trip / 2)
            if let best = state.clock?.estimate(tick.uptime), best.error < trip / 2 { return }
            state.clock = candidate
        }
    }

    /// Only a process-random hash survives the transaction, never the
    /// view, place or install identifier. Nothing here survives relaunch.
    static func key(_ place: ReadingPlace) -> Int {
        var hash = Hasher()
        hash.combine(place.viewID)
        hash.combine(place.device)
        hash.combine(place.move)
        hash.combine(place.mergeKey)
        return hash.finalize()
    }

    func committed(_ key: Int) {
        state.withLock { state in
            let tick = now()
            state.observe(tick)
            guard state.online, let start = state.clock?.estimate(tick.uptime) else { return }
            if state.saves.count >= 64 { state.saves.removeAll(keepingCapacity: true) }
            state.saves[key] = start
        }
    }

    func correction(for place: ReadingPlace, relativeTo date: Date) -> Correction? {
        state.withLock { state in
            state.observe(now())
            guard let start = state.saves[Self.key(place)] else { return nil }
            return Correction(previewOffset: start.time.timeIntervalSince(date), previewError: start.error)
        }
    }

    /// A later iCloud copy may lose the merge and still resolve an
    /// earlier Premium receipt. Neither a rollback nor an intermediate
    /// position superseded in this transaction is an application.
    func observe(_ record: SyncRecord, from carrier: SyncCarrier, replacing previous: ReadingPlace?,
                 taken: Bool, _ db: Database) {
        guard let payload = SyncCoding.decode(ReadingPlacePayload.self, from: record.payload),
              payload.viewID == record.key, let device = payload.device, let move = payload.move,
              let here = try? SyncLog.device(db), device != here else { return }
        let place = ReadingPlace(viewID: payload.viewID, mergeKey: payload.mergeKey, sortDate: payload.sortDate,
                                 updatedAt: payload.updatedAt, move: move, device: device)
        let applied = taken && previous?.identity != place.identity
        let correction = carrier == .iCloud ? SyncCoding.decode(Correction.self, from: record.payload) : nil
        guard applied || correction != nil else { return }
        let key = Self.key(place)
        let view = place.viewID, date = place.updatedAt
        db.afterNextTransaction { db in
            let committed = applied && (try? ReadingPlace.fetchOne(db, key: view)).map(Self.key) == key
            self.received(key, from: carrier, applied: committed, date: date, correction: correction)
        }
    }

    func received(_ key: Int, from carrier: SyncCarrier, applied: Bool, date: Date, correction: Correction?) {
        let sample: Sample? = state.withLock { state in
            let tick = now()
            state.observe(tick)
            if applied && !state.seen.contains(key) {
                state.seen.append(key)
                if state.seen.count > 300 { state.receipts[state.seen.removeFirst()] = nil }
                if let device = state.device, let end = state.clock?.estimate(tick.uptime), state.online {
                    state.receipts[key] = Receipt(end: end, available: tick.uptime - state.availableSince,
                                                  way: carrier == .iCloud ? .iCloud : .premium,
                                                  inView: state.inView, device: device,
                                                  day: Int(floor(tick.date.timeIntervalSince1970 / 86400)))
                }
            }
            guard carrier == .iCloud, let correction, let receipt = state.receipts.removeValue(forKey: key) else { return nil }
            let seconds = receipt.end.time.timeIntervalSince(date) - correction.previewOffset
            let error = receipt.end.error + correction.previewError
            guard correction.previewError >= 0, seconds > error, seconds + error <= receipt.available else { return nil }
            return Sample(seconds: seconds, way: receipt.way, inView: receipt.inView, device: receipt.device, day: receipt.day)
        }
        if let sample { save(sample) }
    }
}

extension PreviewPlaceTiming {
    struct TimedPlace: Encodable {
        let place: ReadingPlacePayload
        let correction: Correction

        func encode(to encoder: any Encoder) throws {
            try place.encode(to: encoder)
            try correction.encode(to: encoder)
        }
    }

    enum History {
        private static let queue = DispatchQueue(label: "dev.bespokebits.influx.place-timing", qos: .utility)
        private static let key = "PreviewPlaceDurations"

        static func keeping(_ samples: [Sample]) -> [Sample] { Array(samples.suffix(300)) }

        private static func read() -> [Sample] {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let samples = try? JSONDecoder().decode([Sample].self, from: data) else { return [] }
            return keeping(samples)
        }

        static func append(_ sample: Sample) {
            queue.async {
                if let data = try? JSONEncoder().encode(keeping(read() + [sample])) {
                    UserDefaults.standard.set(data, forKey: key)
                }
            }
        }

        static func report() async -> String {
            await withCheckedContinuation { continuation in
                queue.async { continuation.resume(returning: summary(read())) }
            }
        }
    }

    public func summary() async -> String { await History.report() }

    static func summary(_ samples: [Sample]) -> String {
        var lines = ["Place sync on this device · first to apply"]
        for way in Way.allCases {
            for visible in [true, false] {
                let times = samples.filter { $0.way == way && $0.inView == visible }.map(\.seconds).sorted()
                let title = "\(way.rawValue) · \(visible ? "In view" : "Hidden")"
                let n = times.count
                guard let slowest = times.last else {
                    lines.append("\(title) · 0 samples")
                    continue
                }
                let median = (times[(n - 1) / 2] + times[n / 2]) / 2
                let p90 = times[(9 * n - 1) / 10]
                func seconds(_ x: Double) -> String { String(format: "%.2f s", x) }
                lines.append("""
                    \(title) · \(n) \(n == 1 ? "sample" : "samples")
                    Median \(seconds(median)) · Slowest tenth from \(seconds(p90)) · Slowest \(seconds(slowest))
                    """)
            }
        }
        lines.append("Only matched, uninterrupted moves with a clock estimate. Both devices need recent iCloud saves.")
        return lines.joined(separator: "\n\n")
    }
}
