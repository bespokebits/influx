// iCloud sync, in a framework of its own: the app embeds it without linking
// it and loads it after the first screen, so CloudKit stays out of launch
// (as InfluxVideo does for AVFoundation and InfluxWebSignIn for
// AuthenticationServices). The app calls `influx_sync_start`, `influx_sync_now`,
// `influx_sync_stop` and `influx_sync_account` through dlsym.
//
// This file holds only CloudKit: a `CKSyncEngine` and its delegate. Every
// decision about what a record means, and which of two changes wins, is in
// InfluxKit, which this framework must not link, because the app
// links it statically. So records cross this boundary as JSON, in the shape
// InfluxKit's `SyncRecord` and friends encode, and this side treats a
// payload as opaque bytes.
import CloudKit
import Foundation
import os

/// Asks the app for the next records to send, as JSON:
/// `{"save": [{"name", "type", "key", "payload", "systemFields"?, "version"}],
///   "delete": ["name"]}`, at most `limit` entries in all. Empty when there
/// is nothing to send.
public typealias NextBatch = @Sendable @convention(block) (Int) -> NSData?
/// Tells the app what the server did, as JSON:
/// `{"saved": [{"name", "version", "systemFields"}], "deleted": ["name"],
///   "unknown": ["name"], "fetched": [{"name", "type", "key", "payload", "systemFields"}],
///   "removed": ["name"], "wasReset": false}`. Returns whether the app kept
/// it: false when its store couldn't merge what was fetched, so the
/// framework mustn't move its place in the server's changes past it.
public typealias DidChange = @Sendable @convention(block) (NSData) -> Bool
/// Hands the app the engine's state to keep, and asks for it at startup.
public typealias SaveState = @Sendable @convention(block) (NSData) -> Bool
/// A direct read requested at this time reached iCloud and was committed.
public typealias Fetched = @Sendable @convention(block) (UInt64) -> Void
/// Tells the app a sync pass (one `influx_sync_now`, or the first one at
/// start) has finished: nil when it reached iCloud, or what went wrong,
/// as the log shows it (`CKError <code> <name> …`); and when the pass
/// began, in monotonic uptime nanoseconds, so the app can tell an older pass that
/// overlapped from the one it asked for.
public typealias Finished = @Sendable @convention(block) (NSString?, UInt64) -> Void

/// The engine running now, if any.
private let engine = OSAllocatedUnfairLock<Engine?>(initialState: nil)

/// Starts syncing the container, continuing from `state` (the bytes last
/// given to `saveState`, or nil the first time). False when CloudKit
/// wouldn't start, e.g. the container isn't available to this build.
@_cdecl("influx_sync_start")
public func influx_sync_start(
    _ container: NSString, _ zone: NSString, _ state: NSData?,
    _ nextBatch: @escaping NextBatch, _ didChange: @escaping DidChange, _ saveState: @escaping SaveState,
    _ finished: @escaping Finished, _ fetched: @escaping Fetched
) -> Bool {
    // Bridged before the lock, since NSString and NSData aren't Sendable.
    let container = container as String, zone = zone as String, state = state as Data?
    return engine.withLock { current in
        current?.stop()
        let started = Engine(
            container: container, zone: zone, state: state,
            nextBatch: nextBatch, didChange: didChange, saveState: saveState, finished: finished, fetched: fetched
        )
        current = started
        return started != nil
    }
}

/// Asks for one sync now: sends what's pending and fetches what's new. The
/// engine syncs on its own too; this is for the reader pulling to refresh,
/// and for the app coming back to the foreground.
@_cdecl("influx_sync_now")
public func influx_sync_now() {
    engine.withLock { $0 }?.syncNow()
}

/// Hands `done` the iCloud account's user record name in `container`, or
/// nil when there is no account or CloudKit can't say. Diagnostics pairing
/// (ADR 0044) hashes it before it leaves the device, to tell the
/// maintainer's installs from anyone else's without a token pasted in.
public typealias AccountName = @Sendable @convention(block) (NSString?) -> Void

@_cdecl("influx_sync_account")
public func influx_sync_account(_ container: NSString, _ done: @escaping AccountName) {
    CKContainer(identifier: container as String).fetchUserRecordID { recordID, _ in
        done(recordID.map { $0.recordName as NSString })
    }
}

/// Stops syncing, as when the reader turns sync off.
@_cdecl("influx_sync_stop")
public func influx_sync_stop() {
    engine.withLock { current in
        current?.stop()
        current = nil
    }
}

// MARK: The engine

private let log = Logger(subsystem: "dev.bespokebits.influx", category: "Sync")

/// Logs a sync event publicly, and keeps the last few in the app's
/// defaults (`InfluxSyncEvents`), so a device's sync can be read from a copy
/// of its container when its logs can't be reached. `kept` false only
/// logs, for debugging: a pass that found nothing says so every few
/// seconds, and kept, those lines pushed everything else out in under two
/// minutes.
private func note(_ message: String, error: Bool = false, kept: Bool = true) {
    if error {
        log.error("\(message, privacy: .public)")
    } else if kept {
        log.notice("\(message, privacy: .public)")
    } else {
        log.debug("\(message, privacy: .public)")
    }
    guard kept else { return }
    let line = "\(Date().ISO8601Format()) \(message)"
    recentEvents.withLock { events in
        events.append(line)
        if events.count > 200 { events.removeFirst(events.count - 200) }
        UserDefaults.standard.set(events, forKey: "InfluxSyncEvents")
    }
}

private let recentEvents = OSAllocatedUnfairLock<[String]>(
    initialState: UserDefaults.standard.stringArray(forKey: "InfluxSyncEvents") ?? []
)

/// One `CKSyncEngine` over one custom zone, with the app's callbacks.
private final class Engine: NSObject, CKSyncEngineDelegate, @unchecked Sendable {
    /// What a record's fields are called in CloudKit. The payload is the
    /// JSON InfluxKit encoded, and `key` is its key. Both are written to
    /// encrypted fields, so iCloud holds them encrypted with a key from the
    /// reader's iCloud Keychain; a field's type is fixed once the schema has
    /// it, so the encrypted ones have names of their own. Records saved
    /// before still have the plain fields until they next change, and are
    /// read from those. CloudKit/schema.ckdb declares all four on every
    /// record type (CloudKitSchemaTests reads them from here).
    private enum Field {
        static let key = "encryptedKey"
        static let payload = "encryptedPayload"
        static let plainKey = "key"
        static let plainPayload = "payload"
    }

    private let zoneID: CKRecordZone.ID
    private let tokenKey: String
    private let nextBatch: NextBatch
    private let didChange: DidChange
    private let saveState: SaveState
    private let finished: Finished
    private let fetchedChanges: Fetched
    private var syncEngine: CKSyncEngine?
    private let database: CKDatabase
    /// The change tag of each record this device last saved, so a direct
    /// fetch skips its own saves coming back instead of merging them again.
    private let savedTags = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
    /// Failures the engine reported record by record (a save it rejected, a
    /// zone it couldn't fetch or save), numbered, so each pass, overlapping
    /// or not, reports the first one since it began even when its fetch
    /// and send returned.
    private let reportedFailures = OSAllocatedUnfairLock(initialState: ReportedFailures())
    private typealias FetchCompletion = @Sendable (String?) -> Void
    /// A return to the timeline needs a fetch started after the return.
    /// Callers arriving during one fetch share the next trip to iCloud.
    private struct DirectFetch {
        var current: [FetchCompletion] = []
        var next: [FetchCompletion] = []
    }
    private let directFetch = OSAllocatedUnfairLock(initialState: DirectFetch())
    /// Serializes the app's short database transactions with durable checkpoints.
    private let deliveryQueue = DispatchQueue(label: "dev.bespokebits.influx.sync-delivery")
    private var delivery = SyncDelivery<Report>()
    /// The version of each record last handed to CloudKit, so a save it
    /// confirms clears that version and no later one (the app keeps a
    /// record pending until the version it sent is confirmed).
    private struct SentVersion: Sendable {
        let version: Int64
        let previewSent: Double?
    }

    private let sentVersions = OSAllocatedUnfairLock<[String: SentVersion]>(initialState: [:])

    init?(container: String, zone: String, state: Data?,
          nextBatch: @escaping NextBatch, didChange: @escaping DidChange, saveState: @escaping SaveState,
          finished: @escaping Finished, fetched: @escaping Fetched) {
        self.zoneID = CKRecordZone.ID(zoneName: zone, ownerName: CKCurrentUserDefaultName)
        // Refetch once on upgrade to recover records skipped before all encrypted fields were available.
        tokenKey = "FluxSyncZoneToken.v3.\(container).\(zone)"
        self.nextBatch = nextBatch
        self.didChange = didChange
        self.saveState = saveState
        self.finished = finished
        self.fetchedChanges = fetched
        let cloud = CKContainer(identifier: container)
        let database = cloud.privateCloudDatabase
        self.database = database
        super.init()

        cloud.accountStatus { status, error in
            note("iCloud account status \(status.rawValue)\(error.map { " error \(Self.describe($0))" } ?? "")")
        }
        var configuration = CKSyncEngine.Configuration(
            database: database,
            stateSerialization: state.flatMap { Self.deserializedState($0) },
            delegate: self
        )
        configuration.automaticallySync = true
        let syncEngine = CKSyncEngine(configuration)
        self.syncEngine = syncEngine
        note("started for \(container), with \(state == nil ? "no saved state" : "saved state")")
        // The zone is created with the first batch; a zone already there is
        // left alone. Pending changes from the app go in now, so a device
        // that was off catches up on the first pass.
        syncNow()
    }

    func stop() {
        syncEngine = nil
    }

    /// One pass: the direct fetch, and the engine's fetch and send, side
    /// by side. Tells the app when all three are done, and the first thing
    /// that failed.
    func syncNow() {
        guard let syncEngine else { return }
        let firstFailure = reportedFailures.withLock { $0.next }
        _ = deliver(nil, fromEngine: false)
        let requests = queuePendingWork()?.requests ?? [.fetch, .send]
        let finished = finished
        let began = DispatchTime.now().uptimeNanoseconds
        Task {
            async let direct: String? = withCheckedContinuation { done in
                self.fetchDirectly { failure in
                    // The direct fetch has committed every incoming row.
                    // An unrelated upload must not hold the reader here.
                    if failure == nil { self.fetchedChanges(began) }
                    done.resume(returning: failure)
                }
            }
            var failure: String?
            for request in requests {
                do {
                    switch request {
                    case .fetch: try await syncEngine.fetchChanges()
                    case .send: try await syncEngine.sendChanges()
                    }
                } catch {
                    let reason = Self.describe(error)
                    note("\(request.rawValue) failed: \(reason)", error: true)
                    failure = failure ?? reason
                }
            }
            let directFailure = await direct
            let reported = self.reportedFailures.withLock { $0.first(since: firstFailure) }
            finished((directFailure ?? failure ?? reported) as NSString?, began)
        }
    }

    // MARK: Fetching without waiting for a push

    /// Fetches the zone's changes since the last direct fetch, without the
    /// engine. `CKSyncEngine.fetchChanges()` only reaches the server when a
    /// push has told it something changed (or, now and then, at launch and
    /// on foreground), and pushes don't always come. On two devices they
    /// were prompt on an iPhone in front and on a Mac that was the active
    /// app, but a Mac that wasn't the active app got one push for seven
    /// changes, and would have shown the rest only when it was next
    /// brought to the front (influx-dev #140). This asks the server every
    /// time, so it must stay until pushes are shown to cover that case.
    /// What it finds goes to the app like the engine's fetches; the merges
    /// don't mind seeing a record twice.
    /// `done` gets nil when the fetch reached the zone, or what failed.
    private func fetchDirectly(then done: @escaping @Sendable (String?) -> Void) {
        let start = directFetch.withLock { fetch in
            if !fetch.current.isEmpty {
                fetch.next.append(done)
                return false
            }
            fetch.current = [done]
            return true
        }
        if start { startDirectFetch() }
    }

    private func startDirectFetch() {
        let (generation, data) = deliveryQueue.sync {
            (delivery.generation, UserDefaults.standard.data(forKey: tokenKey))
        }
        let token = data.flatMap {
            try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0)
        }
        fetchZone(since: token, generation: generation, retried: false)
    }

    private func fetchZone(since token: CKServerChangeToken?, generation: UInt64, retried: Bool) {
        let zoneID = zoneID
        let found = OSAllocatedUnfairLock(initialState: Report())
        // Kept archived: the token type isn't Sendable.
        let latest = OSAllocatedUnfairLock<(token: Data, moreComing: Bool)?>(initialState: nil)
        let configuration = CKFetchRecordZoneChangesOperation.ZoneConfiguration(previousServerChangeToken: token)
        configuration.resultsLimit = 200
        let operation = CKFetchRecordZoneChangesOperation(
            recordZoneIDs: [zoneID], configurationsByRecordZoneID: [zoneID: configuration]
        )
        operation.fetchAllChanges = false
        operation.qualityOfService = .userInitiated
        let savedTags = savedTags
        // A record that failed to come keeps the token where it was, so the
        // next fetch asks for it again.
        let missed = OSAllocatedUnfairLock(initialState: 0)
        operation.recordWasChangedBlock = { id, result in
            guard case .success(let record) = result else {
                if case .failure(let error) = result {
                    note("direct fetch missed \(id.recordName): \(Self.describe(error))", error: true)
                }
                missed.withLock { $0 += 1 }
                return
            }
            let name = record.recordID.recordName
            let own = savedTags.withLock { tags in
                guard let tag = record.recordChangeTag, tags[name] == tag else { return false }
                tags[name] = nil
                return true
            }
            guard !own else { return }
            guard let fetched = Self.fetched(record) else {
                missed.withLock { $0 += 1 }
                return
            }
            found.withLock { $0.fetched.append(fetched) }
        }
        operation.recordWithIDWasDeletedBlock = { id, _ in
            found.withLock { $0.removed.append(id.recordName) }
        }
        // A page token can arrive before the zone finishes. Only the
        // completed zone can satisfy a reader's return to this timeline.
        operation.recordZoneFetchResultBlock = { _, result in
            if case .success(let done) = result,
               let data = try? NSKeyedArchiver.archivedData(withRootObject: done.serverChangeToken, requiringSecureCoding: true) {
                latest.withLock { $0 = (data, done.moreComing) }
            }
        }
        operation.fetchRecordZoneChangesResultBlock = { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                let report = found.withLock { $0 }
                let types = Dictionary(grouping: report.fetched, by: \.type).mapValues(\.count)
                note("fetched directly: \(report.fetched.count) records \(types.sorted { $0.key < $1.key }), \(report.removed.count) deletions",
                     kept: !report.isEmpty)
                // The app has stored them when this returns, so the token
                // only moves past records that are kept. If they weren't,
                // the next fetch asks for them again.
                let page = latest.withLock { $0 }
                let complete = self.deliveryQueue.sync {
                    guard self.delivery.generation == generation,
                          self.apply(report, fromEngine: false),
                          missed.withLock({ $0 }) == 0,
                          let page else { return false }
                    // A fetch that found nothing can bring back the token
                    // it was sent, which needs no writing.
                    if UserDefaults.standard.data(forKey: self.tokenKey) != page.token {
                        UserDefaults.standard.set(page.token, forKey: self.tokenKey)
                    }
                    return true
                }
                if !report.isEmpty { self.queuePendingWork() }
                guard complete, let page else { return self.finishDirectFetch("Some changes didn't arrive") }
                // Persist each committed page so an interrupted first sync resumes.
                // Only the final page satisfies readers waiting on the whole zone.
                if page.moreComing {
                    guard let next = try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: page.token) else {
                        return self.finishDirectFetch("Could not read the next iCloud checkpoint")
                    }
                    self.fetchZone(since: next, generation: generation, retried: retried)
                } else {
                    self.finishDirectFetch(nil)
                }
            case .failure(let error):
                let code = (error as? CKError)?.code
                let partial = (error as? CKError)?.partialErrorsByItemID?.values.compactMap { ($0 as? CKError)?.code } ?? []
                if !retried, code == .changeTokenExpired || partial.contains(.changeTokenExpired) {
                    // Start over from the beginning of the zone.
                    let current = self.deliveryQueue.sync {
                        guard self.delivery.generation == generation else { return false }
                        UserDefaults.standard.removeObject(forKey: self.tokenKey)
                        return true
                    }
                    guard current else { return self.finishDirectFetch("The iCloud account or zone changed") }
                    self.fetchZone(since: nil, generation: generation, retried: true)
                    return
                }
                if code == .zoneNotFound || partial.contains(.zoneNotFound) {
                    // No device has created the zone yet: nothing to fetch.
                    note("fetched directly: no zone yet")
                    let current = self.deliveryQueue.sync {
                        self.delivery.generation == generation && self.apply(nil, fromEngine: false)
                    }
                    self.finishDirectFetch(current ? nil : "The iCloud account or zone changed")
                } else {
                    note("direct fetch failed: \(Self.describe(error))", error: true)
                    self.finishDirectFetch(Self.describe(error))
                }
            }
        }
        database.add(operation)
    }

    /// Ends the direct fetch, telling everyone who waited on it.
    private func finishDirectFetch(_ failure: String?) {
        let (finished, again) = directFetch.withLock { fetch in
            let finished = fetch.current
            fetch.current = fetch.next
            fetch.next = []
            return (finished, !fetch.current.isEmpty)
        }
        for done in finished { done(failure) }
        if again { startDirectFetch() }
    }

    /// Tells the engine which records have local changes, so it asks for
    /// them in `nextRecordZoneChangeBatch`.
    @discardableResult
    private func queuePendingWork() -> Batch? {
        guard let syncEngine, let data = nextBatch(Self.batchLimit),
              let batch = Self.decodeBatch(data) else { return nil }
        syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
        syncEngine.state.add(pendingRecordZoneChanges: batch.changes(in: zoneID))
        return batch
    }

    private static let batchLimit = 400

    // MARK: Sending

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard let data = nextBatch(Self.batchLimit), let batch = Self.decodeBatch(data) else { return nil }
        let records = Dictionary(batch.save.map { ($0.name, $0) }) { _, latest in latest }
        let scope = context.options.scope
        let pending = batch.eligibleChanges(in: zoneID, pending: syncEngine.state.pendingRecordZoneChanges)
            .filter { scope.contains($0) }
        guard !pending.isEmpty else { return nil }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { id in
            guard let outgoing = records[id.recordName] else { return nil }
            self.sentVersions.withLock {
                $0[id.recordName] = SentVersion(version: outgoing.version, previewSent: batch.previewSent)
            }
            // Saving on top of the server's version needs the fields that
            // came with it; without them CloudKit treats this as new.
            let record = outgoing.systemFields.flatMap { Self.record(from: $0) }
                ?? CKRecord(recordType: outgoing.type, recordID: id)
            record.encryptedValues[Field.key] = outgoing.key
            record.encryptedValues[Field.payload] = outgoing.payload
            // Saved on top of a record from before, the plain copies go.
            record[Field.plainKey] = nil
            record[Field.plainPayload] = nil
            return record
        }
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let update):
            if let data = Self.serialized(update.stateSerialization) {
                let checkpoint = data as Data
                deliveryQueue.sync {
                    delivery.saveCheckpoint(checkpoint) { saveState($0 as NSData) }
                }
            }

        case .sentRecordZoneChanges(let sent):
            note("sent \(sent.savedRecords.count) records, \(sent.failedRecordSaves.count) failed")
            var report = Report()
            for saved in sent.savedRecords {
                guard let fields = Self.systemFields(of: saved) else { continue }
                let name = saved.recordID.recordName
                if let tag = saved.recordChangeTag {
                    savedTags.withLock { $0[name] = tag }
                }
                // A version it no longer knows (-1) still updates the change tag.
                let submitted = sentVersions.withLock { $0.removeValue(forKey: name) }
                if report.previewModified == nil, let start = submitted?.previewSent {
                    report.previewSent = start
                    report.previewModified = saved.modificationDate
                }
                report.saved.append(SavedRecord(name: name, version: submitted?.version ?? -1, systemFields: fields))
            }
            for failed in sent.failedRecordSaves {
                if let failure = Self.classify(failed, into: &report, syncEngine: syncEngine, zoneID: zoneID) {
                    noteFailure(failure)
                }
            }
            report.deleted = sent.deletedRecordIDs.map(\.recordName)
            for failed in sent.failedRecordDeletes {
                // A record the server doesn't have is already deleted.
                if failed.value.code == .unknownItem {
                    report.deleted.append(failed.key.recordName)
                } else {
                    note("delete failed for \(failed.key.recordName): \(Self.describe(failed.value))", error: true)
                    noteFailure(Self.describe(failed.value))
                }
            }
            deliver(report, fromEngine: true)

        case .fetchedRecordZoneChanges(let changes):
            note("fetched \(changes.modifications.count) records, \(changes.deletions.count) deletions")
            var report = Report()
            for record in changes.modifications {
                // This device's own save coming back: it already has it.
                let name = record.record.recordID.recordName
                let own = savedTags.withLock { tags in
                    guard let tag = record.record.recordChangeTag, tags[name] == tag else { return false }
                    tags[name] = nil
                    return true
                }
                guard !own, let fetched = Self.fetched(record.record) else { continue }
                report.fetched.append(fetched)
            }
            report.removed = changes.deletions.map(\.recordID.recordName)
            deliver(report, fromEngine: true)

        case .fetchedDatabaseChanges(let changes):
            note("fetched database changes: zones \(changes.modifications.map(\.zoneID.zoneName)), deleted \(changes.deletions.map(\.zoneID.zoneName))")
            // The zone went: on this device's own doing or another's, sync
            // starts over, and the app uploads everything again.
            if changes.deletions.contains(where: { $0.zoneID == zoneID }) {
                deliver(Report(wasReset: true), fromEngine: true)
            }

        case .accountChange(let change):
            note("iCloud account changed: \(change.changeType)")
            switch change.changeType {
            case .signIn:
                deliver(Report(wasReset: true), fromEngine: true)
            case .switchAccounts, .signOut:
                // Another iCloud account, or none: nothing kept about the
                // old one applies.
                deliver(Report(wasReset: true, accountChanged: true), fromEngine: true)
            @unknown default:
                break
            }

        case .didFetchRecordZoneChanges(let done):
            if let error = done.error {
                note("fetching zone \(done.zoneID.zoneName) failed: \(Self.describe(error))", error: true)
                noteFailure(Self.describe(error))
            }

        case .sentDatabaseChanges(let sent):
            for failed in sent.failedZoneSaves {
                note("saving zone \(failed.zone.zoneID.zoneName) failed: \(Self.describe(failed.error))", error: true)
                noteFailure(Self.describe(failed.error))
            }

        case .didFetchChanges:
            note("fetch finished", kept: false)

        case .willFetchChanges, .willFetchRecordZoneChanges,
             .willSendChanges, .didSendChanges:
            break

        @unknown default:
            break
        }
    }

    /// Sorts a failed save: a record the server has a newer version of comes
    /// back as a conflict to merge; a lost record is sent again as new;
    /// anything else is left pending for the engine to retry, and returned
    /// as the pass's failure.
    private static func classify(
        _ failed: CKSyncEngine.Event.SentRecordZoneChanges.FailedRecordSave, into report: inout Report,
        syncEngine: CKSyncEngine, zoneID: CKRecordZone.ID
    ) -> String? {
        let id = failed.record.recordID
        let error = failed.error
        switch error.code {
        case .serverRecordChanged:
            if let server = error.serverRecord, let fetched = fetched(server) {
                report.fetched.append(fetched)
            }
        case .unknownItem:
            report.unknown.append(id.recordName)
        case .zoneNotFound, .userDeletedZone:
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
            syncEngine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
        default:
            note("save failed for \(id.recordName): \(describe(error))", error: true)
            return describe(error)
        }
        return nil
    }

    private func noteFailure(_ failure: String) {
        reportedFailures.withLock { $0.add(failure) }
    }

    /// An error as the log shows it: CloudKit's code by number and name,
    /// since the description alone is often private.
    private static func describe(_ error: any Error) -> String {
        if let error = error as? CKError {
            return "CKError \(error.code.rawValue) \(error.code) \(error.localizedDescription)"
        }
        return String(describing: error)
    }

    /// A pass can retry earlier writes even if iCloud sent nothing this time.
    @discardableResult
    private func deliver(_ report: Report?, fromEngine: Bool) -> Bool {
        let kept = deliveryQueue.sync {
            if report?.wasReset == true {
                delivery.reset()
                UserDefaults.standard.removeObject(forKey: tokenKey)
                savedTags.withLock { $0.removeAll() }
                sentVersions.withLock { $0.removeAll() }
            }
            return apply(report, fromEngine: fromEngine)
        }
        if !kept { noteFailure("Could not store iCloud changes") }
        if let report, !report.isEmpty { queuePendingWork() }
        return kept
    }

    /// Called on the delivery queue so a direct token can commit in the same turn.
    private func apply(_ report: Report?, fromEngine: Bool) -> Bool {
        delivery.receive(report?.isEmpty == true ? nil : report, fromEngine: fromEngine, apply: { report in
            guard let data = try? JSONEncoder().encode(report) else { return false }
            return didChange(data as NSData)
        }, save: { saveState($0 as NSData) })
    }

    // MARK: CKRecord and the app's JSON

    private static func fetched(_ record: CKRecord) -> FetchedRecord? {
        guard let key = record.encryptedValues[Field.key] as? String ?? record[Field.plainKey] as? String,
              let payload = record.encryptedValues[Field.payload] as? Data ?? record[Field.plainPayload] as? Data,
              let fields = systemFields(of: record) else { return nil }
        return FetchedRecord(
            name: record.recordID.recordName, type: record.recordType, key: key,
            payload: payload, systemFields: fields
        )
    }

    /// A record's system fields (its change tag and identity), archived, so
    /// the app can hand them back on the next save.
    private static func systemFields(of record: CKRecord) -> Data? {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    private static func record(from systemFields: Data) -> CKRecord? {
        guard let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: systemFields) else { return nil }
        unarchiver.requiresSecureCoding = true
        defer { unarchiver.finishDecoding() }
        return CKRecord(coder: unarchiver)
    }

    private static func serialized(_ state: CKSyncEngine.State.Serialization?) -> NSData? {
        guard let state else { return nil }
        return try? JSONEncoder().encode(state) as NSData
    }

    private static func deserializedState(_ data: Data) -> CKSyncEngine.State.Serialization? {
        try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
    }

    private static func decodeBatch(_ data: NSData) -> Batch? {
        try? JSONDecoder().decode(Batch.self, from: data as Data)
    }
}

/// The engine's recent failures, numbered in the order they came.
private struct ReportedFailures {
    var next = 0
    var recent: [(number: Int, failure: String)] = []

    mutating func add(_ failure: String) {
        recent.append((next, failure))
        next += 1
        if recent.count > 20 { recent.removeFirst(recent.count - 20) }
    }

    func first(since number: Int) -> String? {
        recent.first { $0.number >= number }?.failure
    }
}

// MARK: The JSON across the boundary

struct Batch: Decodable {
    fileprivate var previewSent: Double?
    fileprivate var save: [OutgoingRecord] = []
    fileprivate var delete: [String] = []

    enum Request: String { case fetch, send }

    /// The direct read still runs in parallel. A phone being put away has
    /// limited time to send its place before the process is suspended.
    var requests: [Request] {
        save.contains { $0.type == "ReadingPlace" } ? [.send, .fetch] : [.fetch, .send]
    }

    func changes(in zone: CKRecordZone.ID) -> [CKSyncEngine.PendingRecordZoneChange] {
        save.map { .saveRecord(CKRecord.ID(recordName: $0.name, zoneID: zone)) }
            + delete.map { .deleteRecord(CKRecord.ID(recordName: $0, zoneID: zone)) }
    }

    /// A restored checkpoint can describe the opposite operation, or a
    /// change the store already acknowledged. A deletion has no record
    /// provider where the engine could check this again.
    func eligibleChanges(in zone: CKRecordZone.ID, pending: [CKSyncEngine.PendingRecordZoneChange]) -> [CKSyncEngine.PendingRecordZoneChange] {
        let pending = Set(pending)
        return changes(in: zone).filter(pending.contains)
    }
}

private struct OutgoingRecord: Decodable {
    var name: String
    var type: String
    var key: String
    var payload: Data
    var systemFields: Data?
    var version: Int64
}

private struct SavedRecord: Encodable, Sendable {
    var name: String
    var version: Int64
    var systemFields: Data
}

private struct FetchedRecord: Encodable, Sendable {
    var name: String
    var type: String
    var key: String
    var payload: Data
    var systemFields: Data
}

private struct Report: Encodable, Sendable {
    var previewSent: Double?
    var previewModified: Date?
    var saved: [SavedRecord] = []
    var deleted: [String] = []
    var unknown: [String] = []
    var fetched: [FetchedRecord] = []
    var removed: [String] = []
    var wasReset = false
    var accountChanged = false

    var isEmpty: Bool {
        saved.isEmpty && deleted.isEmpty && unknown.isEmpty && fetched.isEmpty && removed.isEmpty && !wasReset
    }
}
