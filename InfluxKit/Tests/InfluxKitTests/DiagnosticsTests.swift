import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import InfluxKit

// Diagnostics from a paired test device (ADR 0044): the refresh log, the
// lines the three logs make in the Worker's schema, and the uploader that
// sends them and keeps its place.

private let endpoint = URL(string: "https://diagnostics.example.com/diagnostics/upload")!
private let token = "dg_" + String(repeating: "A", count: 43)
private let t0 = Date(timeIntervalSince1970: 1_793_000_000)

/// An App Attest service that makes `key-1` and "signs" by naming the key.
private final class FakeAppAttest: AppAttestService, @unchecked Sendable {
    let isSupported = true
    private let lock = NSLock()
    private var assertions = 0

    func generateKey() async throws -> String { "key-1" }

    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data {
        Data("attestation:\(keyID)".utf8)
    }

    func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data {
        lock.withLock {
            assertions += 1
            return Data("assertion:\(keyID):\(assertions)".utf8)
        }
    }
}

/// The Worker's challenge, register and upload routes. Uploads are answered
/// by `answer`, which sees each upload's lines; 200 by default.
private final class FakeWorker: @unchecked Sendable {
    private let lock = NSLock()
    private var challenges = 0
    private var answer: @Sendable ([[String: Any]]) -> FakeHTTPClient.Response
    let http = FakeHTTPClient { _ in .init(status: 404) }

    init(answer: @escaping @Sendable ([[String: Any]]) -> FakeHTTPClient.Response = { _ in .init(body: Data(#"{"stored":1}"#.utf8)) }) {
        self.answer = answer
        http.respond { [unowned self] request in self.respond(request) }
    }

    func answer(with answer: @escaping @Sendable ([[String: Any]]) -> FakeHTTPClient.Response) {
        lock.withLock { self.answer = answer }
    }

    /// What a claim is answered with: waiting, until set otherwise.
    private var claimAnswer = FakeHTTPClient.Response(status: 202, body: Data(#"{"status":"waiting"}"#.utf8))

    func answerClaims(with answer: FakeHTTPClient.Response) {
        lock.withLock { claimAnswer = answer }
    }

    /// The bodies of the claims the Worker was sent, in order.
    var claims: [[String: Any]] {
        http.requests.filter { $0.url?.path == "/diagnostics/claim" }.compactMap { request in
            request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
    }

    /// The bodies of the uploads the Worker was sent, in order.
    var uploads: [[String: Any]] {
        http.requests.filter { $0.url?.path == "/diagnostics/upload" }.compactMap { request in
            request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
    }

    /// Every line the Worker was sent, in order, whatever it answered.
    var linesSent: [[String: Any]] {
        uploads.flatMap { (($0["upload"] as? [String: Any])?["lines"] as? [[String: Any]]) ?? [] }
    }

    private func respond(_ request: URLRequest) -> FakeHTTPClient.Response {
        switch request.url?.path {
        case "/oauth/challenge":
            return lock.withLock {
                challenges += 1
                return .init(body: try! JSONSerialization.data(withJSONObject: ["challenge": "challenge-\(challenges)"]))
            }
        case "/oauth/register":
            return .init(status: 201, body: try! JSONSerialization.data(withJSONObject: ["keyId": "key-1"]))
        case "/diagnostics/upload":
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let lines = ((body?["upload"] as? [String: Any])?["lines"] as? [[String: Any]]) ?? []
            return lock.withLock { answer }(lines)
        case "/diagnostics/claim":
            return lock.withLock { claimAnswer }
        default:
            return .init(status: 404)
        }
    }
}

/// A file in a folder of its own, under `TMPDIR` (which a sandboxed run sets) when there is one.
private func temporaryFile() -> URL {
    let base = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        ?? FileManager.default.temporaryDirectory
    return base.appending(path: "diagnostics-\(UUID().uuidString)/Diagnostics.json")
}

private func item(_ source: String, _ id: String, at date: Date, key: String? = nil, url: String? = nil) -> Item {
    Item(sourceID: source, remoteID: id, kind: .post, mergeKey: key ?? "\(source)/\(id)",
         authorName: "Ana", authorHandle: "@ana", body: id, url: url ?? "https://example.com/\(id)", publishedAt: date, fetchedAt: date + 60)
}

private func store() async throws -> InfluxStore {
    let store = try InfluxStore.inMemory()
    try await store.save(sources: [
        Source(id: "social", kind: .mastodonHome, title: "Social", colorIndex: 0),
        Source(id: "x", kind: .mastodonHome, title: "Following", colorIndex: 1),
    ])
    return store
}

private func page(_ store: InfluxStore, _ source: String, _ items: [Item], at now: Date) async throws {
    let state = try await store.fetchState(sourceID: source)
    let request = FetchRequest(direction: .newer, cursor: state?.newerCursor, notBefore: now.addingTimeInterval(-7 * 86_400), now: now)
    let page = FetchedPage(items: items, newer: Cursor(rawValue: "n\(now.timeIntervalSince1970)"), older: Cursor(rawValue: "o"))
    _ = try await store.record(page, for: request, sourceID: source)
}

/// A pairing token that Stop Sharing can take away mid-run.
private final class Keychain: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    init(_ value: String) { self.value = value }
    var stored: String? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func remove() {
        lock.lock()
        value = nil
        lock.unlock()
    }
}

private func uploader(_ store: InfluxStore, _ worker: FakeWorker, file: URL, token: String? = token,
                      keychain: Keychain? = nil, now: Date = t0) -> DiagnosticsUploader {
    let attestation = CallerAttestation(
        service: FakeAppAttest(), keys: InMemoryCredentialStore(), http: worker.http, crypto: .fake(), platform: .ios, appID: "com.example.reader"
    )
    let device = DiagnosticsUploader.Device(platform: .ios, build: "42", os: "iPhone OS 27.2 (24C101)", device: "iPhone16,2")!
    return DiagnosticsUploader(store: store, attestation: attestation, token: { keychain.map { $0.stored } ?? token }, device: device, file: file,
                               endpoint: endpoint, now: { now })
}

private func claimer(_ worker: FakeWorker) -> DiagnosticsClaim {
    let attestation = CallerAttestation(
        service: FakeAppAttest(), keys: InMemoryCredentialStore(), http: worker.http, crypto: .fake(), platform: .ios, appID: "com.example.reader"
    )
    return DiagnosticsClaim(attestation: attestation, endpoint: URL(string: "https://diagnostics.example.com/diagnostics/claim")!)
}

private let claimDevice = DiagnosticsUploader.Device(platform: .ios, build: "42", os: "27.2", device: "iPhone16,2")!

@Suite struct DiagnosticsTests {
    // MARK: Pairing by account

    @Test func theAccountIsADigestThatNamesNoOne() {
        let account = DiagnosticsClaim.account(forRecordName: "_abc123")
        #expect(account == "14a1bc23500a4ac57898600769ee9a8a3af9a578d3b8eae344020fadd9983103")
        #expect(DiagnosticsClaim.account(forRecordName: "_abc124") != account)
    }

    @Test func aClaimWaitsUntilTheAccountIsApproved() async throws {
        let worker = FakeWorker()
        let claim = claimer(worker)
        let account = DiagnosticsClaim.account(forRecordName: "_abc123")
        #expect(await claim.claim(account: account, install: "INSTALL-1", device: claimDevice) == .waiting)
        let sent = try #require(worker.claims.first)
        #expect(sent["account"] as? String == account)
        #expect((sent["challenge"] as? String)?.hasPrefix("challenge-") == true)
        let claimant = try #require(sent["claimant"] as? [String: Any])
        #expect(claimant["install"] as? String == "INSTALL-1")
        #expect(claimant["platform"] as? String == "ios")
        #expect(claimant["device"] as? String == "iPhone16,2")
        #expect(Set(sent.keys) == ["challenge", "account", "claimant"])

        worker.answerClaims(with: .init(body: Data(#"{"token":"\#(token)"}"#.utf8)))
        #expect(await claim.claim(account: account, install: "INSTALL-1", device: claimDevice) == .token(token))
    }

    @Test func aClaimTellsOffFromFailure() async {
        let worker = FakeWorker()
        let claim = claimer(worker)
        let account = DiagnosticsClaim.account(forRecordName: "_abc123")
        worker.answerClaims(with: .init(status: 503, body: Data(#"{"error":"not_configured"}"#.utf8)))
        #expect(await claim.claim(account: account, install: "I", device: claimDevice) == .off)
        worker.answerClaims(with: .init(status: 429, body: Data(#"{"error":"too_many_waiting"}"#.utf8)))
        #expect(await claim.claim(account: account, install: "I", device: claimDevice) == .off)
        worker.answerClaims(with: .init(status: 400, body: Data(#"{"error":"invalid_claim"}"#.utf8)))
        #expect(await claim.claim(account: account, install: "I", device: claimDevice) == .failed("invalid_claim"))
        // A token the Worker could not have made is not kept.
        worker.answerClaims(with: .init(body: Data(#"{"token":"nope"}"#.utf8)))
        #expect(await claim.claim(account: account, install: "I", device: claimDevice) == .failed("malformed answer"))
    }

    // MARK: The refresh log

    @Test func theRefreshLogIsWrittenOnlyWhileTheDeviceShares() async throws {
        let store = try await store()
        let social = Source(id: "social", kind: .mastodonHome, title: "Social", colorIndex: 0)
        let request = FetchRequest(direction: .newer, cursor: nil, notBefore: t0 - 86_400, now: t0)
        _ = try await Refresher(store: store).record(FetchedPage(items: [item("social", "a", at: t0)], newer: nil, older: nil), for: social, request: request)
        #expect(try await store.refreshEvents(since: .distantPast).isEmpty)

        store.keepsRefreshes = true
        _ = try await Refresher(store: store).record(FetchedPage(items: [item("social", "b", at: t0)], newer: nil, older: nil), for: social, request: request)
        let event = try #require(try await store.refreshEvents(since: .distantPast).first)
        #expect(event.sourceID == "social")
        #expect(event.direction == .page)
        #expect(event.outcome == "fetched")
        #expect(event.newItems == 1)
        #expect(event.startedAt <= event.at)

        store.keepsRefreshes = false
        await store.clearRefreshLog()
        #expect(try await store.refreshEvents(since: .distantPast).isEmpty)
    }

    @Test func eachOutcomeIsLoggedInItsOwnTerms() {
        let failed = RefreshEvent(Refresher.Outcome.failed(.badResponse("HTTP 502")), sourceID: "x", direction: .newer, startedAt: t0, at: t0 + 1)
        #expect(failed.outcome == "failed")
        #expect(failed.detail?.contains("HTTP 502") == true)
        let waiting = RefreshEvent(Refresher.Outcome.waiting(until: t0 + 900), sourceID: "x", direction: .newer, startedAt: t0, at: t0)
        #expect(waiting.outcome == "waiting")
        #expect(waiting.until == t0 + 900)
        let older = RefreshEvent(Refresher.Outcome.reachedOldest, sourceID: "x", direction: .older, startedAt: t0, at: t0)
        #expect(older.outcome == "reachedOldest")
        #expect(older.direction == .older)
        let busy = RefreshEvent(Refresher.StreamedOutcome.busy, sourceID: "x", startedAt: t0, at: t0)
        #expect(busy.direction == .stream)
        #expect(busy.outcome == "busy")
    }

    // MARK: Lines

    @Test func theThreeLogsAreMergedByTimeWithEachRowsCopies() async throws {
        let store = try await store()
        store.keepsRefreshes = true
        try await page(store, "social", [item("social", "a", at: t0, key: "post/1")], at: t0 + 60)
        try await page(store, "x", [item("x", "b", at: t0, key: "post/1", url: "https://example.social/ana/status/1")], at: t0 + 120)
        await store.noteInJournal(.merge, "a merge line", at: .distantFuture)
        // Row events take the store's own clock, which is after t0; the
        // refresh, written last, is the oldest, and the journal line the
        // newest though it was written before it.
        await store.noteRefresh(RefreshEvent(at: t0 + 90, startedAt: t0 + 89, sourceID: "x", direction: .newer, outcome: "fetched", newItems: 0))

        let lines = try await store.diagnosticLines(after: DiagnosticsCursor(), notBefore: .distantPast, limit: 100)
        #expect(lines.map(\.log) == [.refresh, .row, .row, .journal])
        let joined = try #require(lines.last { $0.log == .row })
        #expect(joined.event == "joined")
        #expect(joined.mergeKey == "post/1")
        let copies = try #require(joined.copies)
        #expect(copies.count == 2)
        #expect(copies.map(\.source).sorted() == ["social", "x"])
        #expect(copies.contains { $0.address == "https://example.social/ana/status/1" && $0.sourceTitle == "Following" })
        #expect(copies.filter { $0.shown == true }.count == 1)
        let refresh = try #require(lines.first { $0.log == .refresh })
        #expect(refresh.sourceTitle == "Following")
        #expect(refresh.direction == "newer")

        // Past the first two, only what follows them.
        let cursor = DiagnosticsCursor().advanced(past: Array(lines.prefix(2)))
        let rest = try await store.diagnosticLines(after: cursor, notBefore: .distantPast, limit: 100)
        #expect(rest.map(\.log) == [.row, .journal])
        // A limit takes the oldest across the logs.
        #expect(try await store.diagnosticLines(after: DiagnosticsCursor(), notBefore: .distantPast, limit: 2).map(\.log) == [.refresh, .row])
        // Lines older than the window aren't sent.
        #expect(try await store.diagnosticLines(after: DiagnosticsCursor(), notBefore: .distantFuture, limit: 100).map(\.log) == [.journal])
    }

    @Test func aLineEncodesToExactlyTheWorkersFields() async throws {
        let store = try await store()
        try await page(store, "social", [item("social", "a", at: t0)], at: t0 + 60)
        let line = try #require(try await store.diagnosticLines(after: DiagnosticsCursor(), notBefore: .distantPast, limit: 1).first)
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(line)) as? [String: Any])
        let allowed: Set<String> = ["log", "id", "at", "event", "mergeKey", "sortDate", "how", "via", "previous", "line", "offered",
                                    "source", "remoteID", "published", "fetched", "copies"]
        #expect(Set(object.keys).isSubset(of: allowed))
        #expect(object["date"] == nil)
        #expect(object["offered"] == nil, "false is left out")
        #expect(object["log"] as? String == "row")
        #expect((object["at"] as? String)?.hasSuffix("Z") == true)
        let copy = try #require((object["copies"] as? [[String: Any]])?.first)
        #expect(copy["handle"] as? String == "@ana")
        #expect(copy["shown"] as? Bool == true)
    }

    @Test func textIsCutToTheWorkersLimitAtAWholeCharacter() {
        #expect(DiagnosticLine.fit("", 10) == nil)
        #expect(DiagnosticLine.fit(nil, 10) == nil)
        #expect(DiagnosticLine.fit("abc", 10) == "abc")
        // Each emoji is two UTF-16 units, as JavaScript counts.
        let cut = DiagnosticLine.fit(String(repeating: "😀", count: 10), 5)
        #expect(cut == "😀😀")
        #expect(DiagnosticLine.required("", 10) == "?")
        let journal = DiagnosticLine(SyncJournalEntry(id: 1, at: t0, kind: .sync, message: String(repeating: "m", count: 5_000)))
        #expect(journal.message?.utf16.count == 4_000)
    }

    // MARK: The uploader

    @Test func aRunSendsWhatWasLoggedAndKeepsItsPlace() async throws {
        let store = try await store()
        try await page(store, "social", [item("social", "a", at: t0)], at: t0 + 60)
        await store.noteInJournal(.app, "launched", at: t0)
        let worker = FakeWorker()
        let file = temporaryFile()
        let first = uploader(store, worker, file: file)
        await first.upload()
        #expect(await first.status == .upToDate(at: t0))
        #expect(worker.uploads.count == 1)
        let upload = try #require(worker.uploads.first)
        #expect(upload["token"] as? String == token)
        // A fresh challenge from the Worker, not one the app made up.
        #expect((upload["challenge"] as? String)?.hasPrefix("challenge-") == true)
        let sent = try #require(upload["upload"] as? [String: Any])
        #expect(sent["platform"] as? String == "ios")
        #expect(sent["os"] as? String == "27.2")
        #expect(sent["device"] as? String == "iPhone16,2")
        #expect((sent["install"] as? String) == (sent["install"] as? String)?.uppercased())
        #expect(worker.linesSent.count == 2)

        // Another launch picks up where this one stopped, as the same install.
        let second = uploader(store, worker, file: file)
        #expect(await second.install == sent["install"] as? String)
        await second.upload()
        #expect(worker.uploads.count == 1)
        await store.noteInJournal(.app, "came back", at: t0 + 10)
        await second.upload()
        #expect(worker.uploads.count == 2)
        #expect(worker.linesSent.last?["message"] as? String == "came back")
    }

    @Test func aSendMadeDuringARunWaitsForIt() async throws {
        let store = try await store()
        await store.noteInJournal(.app, "launched", at: t0)
        let worker = FakeWorker()
        let uploader = uploader(store, worker, file: temporaryFile())
        async let first: Void = uploader.upload()
        async let second: Void = uploader.upload()
        _ = await (first, second)
        // Both returned with the line sent, and it was sent once.
        #expect(await uploader.status == .upToDate(at: t0))
        #expect(worker.linesSent.count == 1)
    }

    @Test func stoppingSharingEndsARunBeforeItsNextRequest() async throws {
        let store = try await store()
        // More lines than one request takes.
        for index in 1...(DiagnosticsUploader.batchLines + 500) {
            await store.noteInJournal(.app, "line \(index)", at: t0 + Double(index))
        }
        let keychain = Keychain(token)
        let worker = FakeWorker { _ in
            keychain.remove()
            return .init(body: Data(#"{"stored":1}"#.utf8))
        }
        let sender = uploader(store, worker, file: temporaryFile(), keychain: keychain)
        await sender.upload()
        #expect(worker.uploads.count == 1)
        #expect(await sender.status == .notPaired)
    }

    @Test func anUnpairedInstallSendsNothing() async throws {
        let store = try await store()
        await store.noteInJournal(.app, "launched", at: t0)
        let worker = FakeWorker()
        let unpaired = uploader(store, worker, file: temporaryFile(), token: nil)
        await unpaired.upload()
        #expect(await unpaired.status == .notPaired)
        let mistyped = uploader(store, worker, file: temporaryFile(), token: "dg_short")
        await mistyped.upload()
        #expect(await mistyped.status == .notPaired)
        #expect(worker.http.requests.isEmpty)
    }

    @Test func aRetiredTokenStopsTheRunAndKeepsTheLines() async throws {
        let store = try await store()
        await store.noteInJournal(.app, "launched", at: t0)
        let worker = FakeWorker { _ in .init(status: 403, body: Data(#"{"error":"not_paired"}"#.utf8)) }
        let file = temporaryFile()
        let sender = uploader(store, worker, file: file)
        await sender.upload()
        #expect(await sender.status == .notPaired)
        #expect(await sender.cursor == DiagnosticsCursor())

        worker.answer { _ in .init(body: Data(#"{"stored":1}"#.utf8)) }
        await sender.upload()
        #expect(await sender.cursor.journal > 0)
    }

    @Test func aFailedRequestLeavesTheLinesForTheNextRun() async throws {
        let store = try await store()
        await store.noteInJournal(.app, "launched", at: t0)
        let worker = FakeWorker { _ in .init(status: 503) }
        let sender = uploader(store, worker, file: temporaryFile())
        await sender.upload()
        #expect(await sender.status == .failed(at: t0, reason: "answered 503"))
        #expect(await sender.cursor == DiagnosticsCursor())

        worker.answer { _ in .init(status: 429, body: Data(#"{"error":"daily_limit"}"#.utf8)) }
        await sender.upload()
        #expect(await sender.status == .dailyLimit(at: t0))
        #expect(await sender.cursor == DiagnosticsCursor())
    }

    @Test func aLineTheWorkerRefusesIsFoundAndSkippedAlone() async throws {
        let store = try await store()
        for index in 1...6 {
            await store.noteInJournal(.app, index == 4 ? "bad" : "line \(index)", at: t0 + Double(index))
        }
        let worker = FakeWorker { lines in
            lines.contains { $0["message"] as? String == "bad" } ? .init(status: 400, body: Data(#"{"error":"invalid_upload"}"#.utf8))
                : .init(body: Data(#"{"stored":1}"#.utf8))
        }
        let sender = uploader(store, worker, file: temporaryFile())
        await sender.upload()
        #expect(await sender.status == .upToDate(at: t0))
        #expect(await sender.skipped == 1)
        // Every good line reached the Worker in a stored upload.
        let stored = worker.linesSent.compactMap { $0["message"] as? String }.filter { $0 != "bad" }
        #expect(Set(stored) == Set((1...6).filter { $0 != 4 }.map { "line \($0)" }))
    }

    @Test func aRefusedLineIsStillFoundWhenTheSearchOutlastsARun() async throws {
        let store = try await store()
        // Finding one line among 1,100 takes more requests than a run makes.
        for index in 1...1_100 {
            await store.noteInJournal(.app, index == 700 ? "bad" : "line \(index)", at: t0 + Double(index))
        }
        let worker = FakeWorker { lines in
            lines.contains { $0["message"] as? String == "bad" } ? .init(status: 400, body: Data(#"{"error":"invalid_upload"}"#.utf8))
                : .init(body: Data(#"{"stored":1}"#.utf8))
        }
        let sender = uploader(store, worker, file: temporaryFile())
        await sender.upload()
        #expect(worker.uploads.count == DiagnosticsUploader.requestsPerRun)
        #expect(await sender.status == .sending(at: t0))
        #expect(await sender.skipped == 0)
        // The next run carries the search on from where this one stopped,
        // rather than starting again from a whole batch.
        await sender.upload()
        #expect(await sender.status == .upToDate(at: t0))
        #expect(await sender.skipped == 1)
        #expect(worker.uploads.count == DiagnosticsUploader.requestsPerRun + 7)
        let stored = worker.linesSent.compactMap { $0["message"] as? String }.filter { $0 != "bad" }
        #expect(Set(stored) == Set((1...1_100).filter { $0 != 700 }.map { "line \($0)" }))
    }
}
