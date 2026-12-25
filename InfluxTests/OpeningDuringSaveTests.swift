// A timeline that opens while the last one's reading place is still being
// written opens on that place, not on the one it replaces.
import CoreGraphics
import Foundation
import InfluxKit
import Testing
@testable import Influx

@MainActor
@Test func reopeningWhileThePlaceIsSavedOpensWhereTheReaderLeft() async throws {
    // On disk, so the new timeline's reads don't wait for the write.
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try InfluxStore(path: folder.appending(path: "influx.sqlite").path())
    try await SeedFeed.load(into: store, count: 200)
    let rows = try await store.rows(inView: SavedView.allID)
    let old = rows[rows.count / 4]
    _ = try await store.moveReadingPlace(viewID: SavedView.allID, to: (old.sortDate, old.mergeKey))

    let (first, firstSurface) = try await open(store, rows: rows.count)
    #expect(first.placeKey == old.mergeKey)
    let left = rows.count / 2
    firstSurface.scroll(to: first.model.offsets[left])
    first.stop()
    let place = try #require(first.placeKey)
    #expect(place != old.mergeKey)

    let (second, secondSurface) = try await open(store, rows: rows.count)
    #expect(second.placeKey == place)
    #expect(!secondSurface.tops.contains { abs($0 - second.model.offsets[rows.count / 4]) < 1 })
    second.stop()
}

@MainActor
private func open(_ store: InfluxStore, rows: Int) async throws -> (TimelineController, OpeningSurface) {
    let timeline = TimelineController(store: store)
    let surface = OpeningSurface()
    surface.timeline = timeline
    timeline.surface = surface
    timeline.start()
    timeline.use(RowEnvironment(width: 390, scale: 2, dark: false, typography: Typography()))
    for _ in 0..<500 where timeline.model.count != rows {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(timeline.model.count == rows)
    return (timeline, surface)
}

/// A viewport with no view behind it, which keeps every place it was sent.
@MainActor
private final class OpeningSurface: TimelineSurface {
    var visibleRowsDrawn = true
    weak var timeline: TimelineController?
    var viewportTop: CGFloat = 0
    let viewportHeight: CGFloat = 600
    var isScrolling = false
    var isReaderInput = false
    private(set) var tops: [CGFloat] = []

    func setViewportTop(_ y: CGFloat, animated: Bool) {
        viewportTop = max(0, min(y, (timeline?.model.totalHeight ?? 0) - viewportHeight))
        tops.append(viewportTop)
        timeline?.scrolled()
    }

    func scroll(to y: CGFloat) {
        isScrolling = true
        isReaderInput = true
        setViewportTop(y, animated: false)
        isScrolling = false
        isReaderInput = false
    }

    func show(_ keys: [String], reload: Bool, reconfigure: [String]) async {}
    func refreshCell(_ key: String) {}
    func showUnread(_ count: Int) {}
    func showScrollBack(_ label: ScrollBackButton.Label?) {}
    func flash(_ frame: CGRect) {}
}
