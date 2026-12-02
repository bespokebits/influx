import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Sends a paired test device's diagnostics to the OAuth Worker (ADR 0044),
/// so an agent reads what happened to a post there instead of asking the
/// maintainer to copy it out of Row Details.
///
/// Each run sends the lines logged since the last one the Worker took, in
/// batches the Worker's limits allow, every request attested like a
/// performance report and carrying the pairing token. Where the logs have
/// been sent to is kept in a small file with the install's diagnostics ID,
/// a random UUID that names no person. A line is never lost by a failed
/// request: the place only moves once the Worker has taken it. A line the
/// Worker refuses as malformed is found by halving the batch, and skipped.
public actor DiagnosticsUploader {
    /// Where lines go.
    public static let endpoint = URL(string: "https://influx.bespokebits.dev/diagnostics/upload")!
    /// The most lines a batch carries, as the Worker takes.
    public static let batchLines = 2_000
    /// The most bytes a batch's body may be: under the Worker's 1,000,000.
    public static let batchBytes = 900_000
    /// The most requests a run makes. Each one costs an assertion from the
    /// App Attest key's daily allowance, which Bluesky's requests share.
    public static let requestsPerRun = 10
    /// How far back a first run, or one after a long gap, reaches: the
    /// refresh log keeps no more.
    public static let lookBack: TimeInterval = 2 * 86_400

    /// The device, in the Worker's terms.
    public struct Device: Sendable, Hashable {
        public var platform: CallerAttestation.Platform
        public var build: String
        public var os: String
        public var device: String

        /// Nil when the build, OS or model can't be put in the Worker's
        /// terms: dotted digits of at most 20 characters, and a model of
        /// letters, digits and commas.
        public init?(platform: CallerAttestation.Platform, build: String, os: String, device: String) {
            guard let build = PerformanceReport.dotted(build), let os = PerformanceReport.dotted(os) else { return nil }
            let device = String(device.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ",") }.prefix(24))
            guard !device.isEmpty else { return nil }
            self.platform = platform
            self.build = build
            self.os = os
            self.device = device
        }
    }

    /// How the last run ended, for the setting to show.
    public enum Status: Sendable, Hashable {
        /// No run has finished yet.
        case notYet
        /// Everything logged was sent.
        case upToDate(at: Date)
        /// This run's requests ran out with lines still to send; the next
        /// run carries on.
        case sending(at: Date)
        /// No pairing token, or the Worker no longer takes this one.
        case notPaired
        /// The Worker has taken this install's share for today.
        case dailyLimit(at: Date)
        /// The Worker couldn't be reached, or the install couldn't attest:
        /// the lines wait for the next run.
        case failed(at: Date, reason: String)
    }

    /// What is kept between runs.
    struct Saved: Codable, Hashable {
        var install: String
        var cursor: DiagnosticsCursor
        /// Lines the Worker refused as malformed, all told.
        var skipped: Int = 0
        /// How many lines the next batch may carry while a refused one is
        /// being looked for. Kept between runs, because finding it among
        /// 2,000 can take more requests than one run makes.
        var narrowed: Int?
        /// Whether the last answer was a refusal. The batch after one is the
        /// first half of the refused batch; when it is stored, the refused
        /// line is in the half after it, so the search keeps its size once
        /// more instead of starting over.
        var refusedLast: Bool?
    }

    /// What one request came to.
    enum Answer: Equatable {
        case stored
        case invalid
        case tooLarge
        case notPaired
        case dailyLimit
        case failed(String)
    }

    struct NotAttested: Error {}

    private let store: InfluxStore
    private let attestation: CallerAttestation
    private let token: @Sendable () -> String?
    private let device: Device
    private let file: URL
    private let endpoint: URL
    private let now: @Sendable () -> Date
    private var saved: Saved
    /// The run under way, which a later call waits for.
    private var current: Task<Void, Never>?
    public private(set) var status: Status = .notYet
    /// Lines the Worker took since launch.
    public private(set) var sentThisRun = 0

    /// `token` reads the pairing token, which only the maintainer's own
    /// installs hold; `file` keeps the install's diagnostics ID and how far
    /// each log has been sent.
    public init(store: InfluxStore, attestation: CallerAttestation, token: @escaping @Sendable () -> String?, device: Device,
                file: URL, endpoint: URL = DiagnosticsUploader.endpoint, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.attestation = attestation
        self.token = token
        self.device = device
        self.file = file
        self.endpoint = endpoint
        self.now = now
        saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
            ?? Saved(install: UUID().uuidString.uppercased(), cursor: DiagnosticsCursor())
    }

    /// This install's diagnostics ID, as the Worker files its lines under.
    public var install: String { saved.install }
    /// How far each log has been sent.
    public var cursor: DiagnosticsCursor { saved.cursor }
    /// Lines the Worker refused as malformed, all told.
    public var skipped: Int { saved.skipped }

    /// Whether a token is one the Worker could have made.
    public static func isWellFormed(_ token: String) -> Bool {
        guard token.hasPrefix("dg_"), token.utf8.count == 46 else { return false }
        return token.utf8.dropFirst(3).allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || byte == 0x2D || byte == 0x5F
        }
    }

    /// Sends what was logged since the last run. A call made while
    /// another runs waits for that one, so a send made as the app leaves
    /// ends only once the lines are gone.
    public func upload() async {
        if let current {
            await current.value
            return
        }
        let run = Task { await self.run() }
        current = run
        await run.value
        current = nil
    }

    /// Ends the run under way after its current request: Stop Sharing.
    public func cancel() {
        current?.cancel()
    }

    private func run() async {
        guard let token = token()?.trimmingCharacters(in: .whitespacesAndNewlines), Self.isWellFormed(token) else {
            status = .notPaired
            return
        }
        var requests = 0
        while requests < Self.requestsPerRun {
            // Stop Sharing, here or on another device, ends the run between
            // requests rather than after the last.
            guard !Task.isCancelled, self.token()?.trimmingCharacters(in: .whitespacesAndNewlines) == token else {
                status = .notPaired
                return
            }
            let lines: [DiagnosticLine]
            do {
                lines = try await store.diagnosticLines(
                    after: saved.cursor, notBefore: now().addingTimeInterval(-Self.lookBack), limit: saved.narrowed ?? Self.batchLines
                )
            } catch {
                status = .failed(at: now(), reason: "reading the logs")
                return
            }
            guard !lines.isEmpty else {
                status = .upToDate(at: now())
                return
            }
            guard let batch = fitted(lines, token: token) else {
                status = .failed(at: now(), reason: "encoding")
                return
            }
            requests += 1
            switch await send(payload(batch), token: token) {
            case .stored:
                // A batch stored right after a refusal leaves the refused
                // line in the next one of the same size. Otherwise the line
                // is gone (older than the look-back) or never was, and
                // batches go back to whole.
                if saved.refusedLast != true { saved.narrowed = nil }
                saved.refusedLast = nil
                move(past: batch)
                sentThisRun += batch.count
            case .invalid, .tooLarge:
                if batch.count > 1 {
                    // Halved until the line the Worker refuses is alone.
                    // Rounded up, so the half after a stored first half
                    // is never the larger.
                    saved.narrowed = (batch.count + 1) / 2
                    saved.refusedLast = true
                    save()
                } else {
                    saved.skipped += 1
                    saved.narrowed = nil
                    saved.refusedLast = nil
                    move(past: batch)
                }
            case .notPaired:
                status = .notPaired
                return
            case .dailyLimit:
                status = .dailyLimit(at: now())
                return
            case let .failed(reason):
                status = .failed(at: now(), reason: reason)
                return
            }
        }
        status = .sending(at: now())
    }

    /// The most of `lines`, from the start, whose upload fits the Worker's
    /// size.
    private func fitted(_ lines: [DiagnosticLine], token: String) -> [DiagnosticLine]? {
        var batch = lines
        while true {
            // The challenge is a short ID; leave room for it.
            guard let body = try? JSONEncoder().encode(Body(challenge: "", token: token, upload: payload(batch))) else { return nil }
            if body.count + 200 <= Self.batchBytes || batch.count == 1 { return batch }
            batch = Array(batch.prefix(batch.count / 2))
        }
    }

    private func payload(_ lines: [DiagnosticLine]) -> Upload {
        Upload(install: saved.install, platform: device.platform.rawValue, build: device.build, os: device.os,
               device: device.device, lines: lines)
    }

    private func move(past batch: [DiagnosticLine]) {
        saved.cursor = saved.cursor.advanced(past: batch)
        save()
    }

    private struct Upload: Encodable, Sendable {
        var install: String
        var platform: String
        var build: String
        var os: String
        var device: String
        var lines: [DiagnosticLine]
    }

    private struct Body: Encodable, Sendable {
        var challenge: String
        var token: String
        var upload: Upload
    }

    private struct Refusal: Decodable {
        var error: String?
    }

    private func send(_ upload: Upload, token: String) async -> Answer {
        do {
            let (data, response) = try await attestation.send(to: endpoint) { challenge in
                guard let challenge else { throw NotAttested() }
                return try JSONEncoder().encode(Body(challenge: challenge, token: token, upload: upload))
            }
            switch response.statusCode {
            case 200..<300:
                return .stored
            case 400:
                return .invalid
            case 413:
                return .tooLarge
            case 429:
                let code = (try? JSONDecoder().decode(Refusal.self, from: data))?.error
                return code == "daily_limit" ? .dailyLimit : .failed("busy")
            case 403:
                let code = (try? JSONDecoder().decode(Refusal.self, from: data))?.error
                return code == "not_paired" ? .notPaired : .failed(code ?? "refused")
            default:
                return .failed("answered \(response.statusCode)")
            }
        } catch is NotAttested {
            return .failed("not attested")
        } catch {
            return .failed("unreachable")
        }
    }

    private func save() {
        // Written beside the file and renamed over it, so a run that stops
        // part way leaves the old file whole.
        let written = file.appendingPathExtension("new")
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(saved).write(to: written)
            guard rename(written.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            // The place is still in memory for this run.
            try? FileManager.default.removeItem(at: written)
        }
    }
}
