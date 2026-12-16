import Foundation
import Testing
@testable import InfluxKit

// Crash and freeze reports (ADR 0056): the journal's line for each one
// MetricKit reports, the reports kept on the device, and the Mac's file that
// says a run ended without quitting.

private func folder() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "CrashAndFreezeReportsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
}

/// The time every line below names.
private let then = "at 1970-01-01T00:00:00.000Z"

@Test func aCrashNamesWhenItsExceptionSignalAndReason() {
    let crash = CrashAndFreezeReports.Diagnosis(
        kind: .crash, at: 0, build: "53", exceptionType: 1, signal: 11, terminationReason: " Namespace SIGNAL, Code 11 "
    )
    #expect(CrashAndFreezeReports.journalLine(for: crash) == "build 53 crashed \(then) (EXC_BAD_ACCESS, SIGSEGV): Namespace SIGNAL, Code 11")
}

@Test func aCrashWithLittleToSaySaysOnlyThatItCrashed() {
    let crash = CrashAndFreezeReports.Diagnosis(kind: .crash, at: 0, build: "", exceptionType: 99, terminationReason: "")
    #expect(CrashAndFreezeReports.journalLine(for: crash) == "Influx crashed \(then) (exception 99)")
    #expect(CrashAndFreezeReports.journalLine(for: .init(kind: .crash, at: 0, build: "53")) == "build 53 crashed \(then)")
}

@Test func aFreezeSaysWhenAndHowLongItLasted() {
    #expect(CrashAndFreezeReports.journalLine(for: .init(kind: .freeze, at: 0, build: "53", seconds: 11.6)) == "build 53 froze \(then) for 12 s")
    #expect(CrashAndFreezeReports.journalLine(for: .init(kind: .freeze, at: 0, build: "53")) == "build 53 froze \(then)")
}

@Test func aDiagnosisDecodesFromInfluxMetricsJSON() throws {
    let json = #"[{"kind":"freeze","at":1797436434,"build":"53","seconds":4.5,"report":"{}"}]"#
    let decoded = try JSONDecoder().decode([CrashAndFreezeReports.Diagnosis].self, from: Data(json.utf8))
    #expect(decoded == [.init(kind: .freeze, at: 1_797_436_434, build: "53", seconds: 4.5, report: "{}")])
}

@Test func reportsAreKeptOnceAndOnlyTheNewest() throws {
    let place = folder()
    defer { try? FileManager.default.removeItem(at: place) }
    let reports = (0 ..< 5).map { CrashAndFreezeReports.Diagnosis(kind: .crash, at: Double(1_797_436_000 + $0 * 60), build: "53", report: "{\"n\":\($0)}") }
    try CrashAndFreezeReports.save(Array(reports.prefix(3)), in: place, keeping: 3)
    // Delivered again: nothing is written twice.
    try CrashAndFreezeReports.save([reports[0]], in: place, keeping: 3)
    #expect(try FileManager.default.contentsOfDirectory(atPath: place.path).count == 3)

    try CrashAndFreezeReports.save(Array(reports.suffix(2)), in: place, keeping: 3)
    let kept = try FileManager.default.contentsOfDirectory(atPath: place.path).sorted()
    #expect(kept.count == 3)
    let texts = try kept.map { try String(contentsOf: place.appending(path: $0), encoding: .utf8) }
    #expect(texts == ["{\"n\":2}", "{\"n\":3}", "{\"n\":4}"])
    #expect(kept.allSatisfy { $0.hasPrefix("2026") && $0.contains(" crash ") })
}

@Test func twoOfAKindAtOneTimeAreBothKept() throws {
    let place = folder()
    defer { try? FileManager.default.removeItem(at: place) }
    let first = CrashAndFreezeReports.Diagnosis(kind: .freeze, at: 1_797_436_000, build: "53", report: "{\"a\":1}")
    var second = first
    second.report = "{\"a\":2}"
    try CrashAndFreezeReports.save([first, second], in: place)
    #expect(try FileManager.default.contentsOfDirectory(atPath: place.path).count == 2)
}

@Test func aRunThatNeverQuitIsFoundAtTheNextStart() throws {
    let place = folder()
    defer { try? FileManager.default.removeItem(at: place) }
    let marker = RunMarker(file: place.appending(path: "Running"))
    let first = Date(timeIntervalSince1970: 1_797_436_000)

    #expect(marker.begin(at: first) == nil)
    // That run never quit.
    #expect(marker.begin(at: first.addingTimeInterval(600)) == first)
    // This one does.
    marker.end()
    #expect(marker.begin(at: first.addingTimeInterval(1_200)) == nil)
}

@Test func anUnreadableMarkerStillSaysTheRunDidntQuit() throws {
    let place = folder()
    defer { try? FileManager.default.removeItem(at: place) }
    let file = place.appending(path: "Running")
    try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
    try Data("garbled".utf8).write(to: file)
    #expect(RunMarker(file: file).begin() == .distantPast)
}

@Test func theUncleanEndLineSaysWhenTheRunStarted() {
    let line = CrashAndFreezeReports.uncleanEndLine(started: Date(timeIntervalSince1970: 1_797_436_000))
    #expect(line.hasPrefix("the run that started 2026-"))
    #expect(line.hasSuffix("ended without quitting: it crashed, froze, or was force quit"))
}
