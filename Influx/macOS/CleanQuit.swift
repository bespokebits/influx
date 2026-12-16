import Foundation
import InfluxKit

/// Notes in the sync journal when the Mac's last run ended without
/// quitting: it crashed, froze until it was ended, or was force quit
/// (ADR 0056). MetricKit reports the first two at the next launch, but not
/// a force quit, and a run that just stopped otherwise leaves only a gap in
/// the logs.
@MainActor
enum CleanQuit {
    /// Application Support/<bundle ID>/Running, beside the library. Never
    /// synced.
    private static let marker: RunMarker? = {
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                          appropriateFor: nil, create: true) else { return nil }
        let folder = support.appending(path: FieldPerformance.releaseBundleID, directoryHint: .isDirectory)
        return RunMarker(file: folder.appending(path: "Running"))
    }()

    private static var begun = false

    /// The run starts: if the last one never quit, the journal says so.
    /// Once a run: a second window, or the app reopening its library,
    /// starts no new run.
    static func begin(store: InfluxStore) {
        guard !begun else { return }
        begun = true
        guard let started = marker?.begin() else { return }
        let line = CrashAndFreezeReports.uncleanEndLine(started: started)
        Task { await store.noteInJournal(.app, line) }
    }

    /// The app is quitting as it should.
    static func end() {
        marker?.end()
    }
}
