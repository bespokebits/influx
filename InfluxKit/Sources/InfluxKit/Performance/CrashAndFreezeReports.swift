import Foundation

// Crash and freeze reports (ADR 0056). A test install already hears from
// MetricKit each day (ADR 0034); MetricKit also tells it, at its next launch,
// when an earlier run crashed or froze. Each one gets a line in the sync
// journal, so a gap in a device's logs says why it is there, and the full
// report, with its call stacks, is kept in Application Support on the
// device and never sent. On the Mac a small file also says when the last run
// ended without quitting, which catches a force quit too, since MetricKit
// reports none.

public enum CrashAndFreezeReports {
    /// One crash or freeze, as InfluxMetrics sends it from MetricKit: its
    /// `Diagnosed`, field for field.
    public struct Diagnosis: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable {
            case crash
            case freeze
        }

        public var kind: Kind
        /// The end of the period MetricKit's payload covers, in seconds
        /// since 1970: as close to when it happened as MetricKit says.
        /// Named in the journal's line, which is dated when it arrives.
        public var at: Double
        /// The build that crashed or froze.
        public var build: String
        /// A crash's Mach exception type and signal, as numbers.
        public var exceptionType: Int?
        public var signal: Int?
        /// A crash's reason, as the system words it, such as
        /// "Namespace SIGNAL, Code 11".
        public var terminationReason: String?
        /// How long a freeze lasted.
        public var seconds: Double?
        /// MetricKit's own JSON for it, with its call stacks.
        public var report: String

        public init(kind: Kind, at: Double, build: String, exceptionType: Int? = nil, signal: Int? = nil,
                    terminationReason: String? = nil, seconds: Double? = nil, report: String = "") {
            self.kind = kind
            self.at = at
            self.build = build
            self.exceptionType = exceptionType
            self.signal = signal
            self.terminationReason = terminationReason
            self.seconds = seconds
            self.report = report
        }

        public var date: Date { Date(timeIntervalSince1970: at) }
    }

    /// How many reports are kept on the device; older ones are deleted.
    public static let kept = 20

    /// The sync journal's line for a crash or freeze, such as
    /// "build 53 crashed at <time> (EXC_BAD_ACCESS, SIGSEGV): Namespace
    /// SIGNAL, Code 11" or "build 53 froze at <time> for 12 s". The line is
    /// written when MetricKit delivers it, which can be days later, so it
    /// names when it happened: a line dated then would be too old for the
    /// diagnostics upload, which takes only the last 2 days (ADR 0044).
    public static func journalLine(for diagnosis: Diagnosis) -> String {
        let build = diagnosis.build.isEmpty ? "Influx" : "build \(diagnosis.build)"
        let when = "at \(SyncJournal.stamp(diagnosis.date))"
        switch diagnosis.kind {
        case .crash:
            let names = [diagnosis.exceptionType.map(exceptionName), diagnosis.signal.map(signalName)].compactMap { $0 }
            var line = "\(build) crashed \(when)"
            if !names.isEmpty { line += " (\(names.joined(separator: ", ")))" }
            if let reason = diagnosis.terminationReason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                line += ": \(reason)"
            }
            return line
        case .freeze:
            let length = diagnosis.seconds.map { " for \(Int($0.rounded())) s" } ?? ""
            return "\(build) froze \(when)\(length)"
        }
    }

    /// The sync journal's line for a Mac run that ended without quitting.
    public static func uncleanEndLine(started: Date) -> String {
        "the run that started \(SyncJournal.stamp(started)) ended without quitting: it crashed, froze, or was force quit"
    }

    /// Keeps each report in `folder`, one file each, named by when it
    /// happened, and deletes all but the newest `kept`. A report already
    /// there is left as it is.
    public static func save(_ diagnoses: [Diagnosis], in folder: URL, keeping kept: Int = kept) throws {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        for diagnosis in diagnoses {
            let file = folder.appending(path: fileName(for: diagnosis))
            guard !files.fileExists(atPath: file.path) else { continue }
            try Data(diagnosis.report.utf8).write(to: file, options: .atomic)
        }
        let reports = try files.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".json") }
            .sorted()
        for name in reports.dropLast(kept) {
            try? files.removeItem(at: folder.appending(path: name))
        }
    }

    /// Such as "20261216T183354Z crash 1.json": sorts by time, and is
    /// different for two of a kind in one payload.
    static func fileName(for diagnosis: Diagnosis) -> String {
        let stamp = Date.ISO8601FormatStyle(
            dateSeparator: .omitted, dateTimeSeparator: .standard, timeSeparator: .omitted,
            timeZoneSeparator: .omitted, includingFractionalSeconds: false, timeZone: TimeZone(secondsFromGMT: 0)!
        ).format(diagnosis.date)
        let digest = diagnosis.report.utf8.reduce(into: UInt32(2_166_136_261)) { hash, byte in
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }
        return "\(stamp) \(diagnosis.kind.rawValue) \(String(digest, radix: 16)).json"
    }

    /// A Mach exception type's name, as a crash report shows it.
    static func exceptionName(_ type: Int) -> String {
        let names = [
            1: "EXC_BAD_ACCESS", 2: "EXC_BAD_INSTRUCTION", 3: "EXC_ARITHMETIC", 4: "EXC_EMULATION",
            5: "EXC_SOFTWARE", 6: "EXC_BREAKPOINT", 7: "EXC_SYSCALL", 8: "EXC_MACH_SYSCALL",
            9: "EXC_RPC_ALERT", 10: "EXC_CRASH", 11: "EXC_RESOURCE", 12: "EXC_GUARD", 13: "EXC_CORPSE_NOTIFY",
        ]
        return names[type] ?? "exception \(type)"
    }

    /// A signal's name on Apple's platforms, whose numbers these are.
    static func signalName(_ signal: Int) -> String {
        let names = [
            1: "SIGHUP", 2: "SIGINT", 3: "SIGQUIT", 4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT", 7: "SIGEMT",
            8: "SIGFPE", 9: "SIGKILL", 10: "SIGBUS", 11: "SIGSEGV", 12: "SIGSYS", 13: "SIGPIPE",
            14: "SIGALRM", 15: "SIGTERM",
        ]
        return names[signal] ?? "signal \(signal)"
    }
}

/// A file that says a run is under way: written as the app starts and
/// deleted as it quits, so a file found at the next start means that run
/// never quit. The Mac's only: an iPhone app is ended by the system without
/// being told, every day.
public struct RunMarker: Sendable {
    public let file: URL

    public init(file: URL) {
        self.file = file
    }

    /// Starts a run at `now`. Returns when the last run started, if it
    /// ended without quitting.
    @discardableResult
    public func begin(at now: Date = Date()) -> Date? {
        let earlier = (try? Data(contentsOf: file)).flatMap { data in
            try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(String(decoding: data, as: UTF8.self))
        }
        let leftOver = earlier != nil || FileManager.default.fileExists(atPath: file.path)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(SyncJournal.stamp(now).utf8).write(to: file, options: .atomic)
        guard leftOver else { return nil }
        // A file that can't be read still says a run didn't quit; when it
        // started is then unknown, and `distantPast` says so.
        return earlier ?? .distantPast
    }

    /// Ends the run: it quit.
    public func end() {
        try? FileManager.default.removeItem(at: file)
    }
}
