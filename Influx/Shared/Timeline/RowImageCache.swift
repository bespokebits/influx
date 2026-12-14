// Row bitmaps for the rows around the viewport. Rows ahead of the scroll are
// rendered off the main thread, nearest first, so a cell normally finds its
// image ready. Nothing is ever drawn on the main thread: a miss shows plain
// paper, renders at once in the background, and `onReady` fills the cell in.
// A row drawn before its images loaded is drawn again when they land.
import CoreGraphics
import Foundation
import InfluxKit

@MainActor
final class RowImageCache {
    /// Rows rendered ahead of the visible range in the scroll direction, and
    /// behind it. 24 both ways missed 33 rows in 31 s of trackpad flings
    /// during the prototype.
    static let ahead = 48
    static let behind = 8
    /// Rows kept around the visible range before eviction.
    static let keep = 64
    /// The most the kept bitmaps may take, as estimated from their pixel
    /// sizes. Row bitmaps are a whole row wide at the display's scale, so
    /// 64 rows each way held about 500 MB on a Mac, with Core Animation
    /// holding another 250 MB beside them. Rows beyond the budget are
    /// dropped farthest first; the visible rows always stay. The budget
    /// still holds the whole prefetch window for typical rows.
    #if os(macOS)
    static let byteBudget = 192 * 1024 * 1024
    #else
    static let byteBudget = 320 * 1024 * 1024
    #endif

    private(set) var misses = 0
    /// Called with a row's merge key when its bitmap arrives after a miss.
    var onReady: ((String) -> Void)?
    private var environment: RowEnvironment?
    private var images: [String: CGImage] = [:]
    /// Rows with a render in flight, and the ticket of the newest request.
    /// Only that request's bitmap is kept, so a bitmap of content that has
    /// since changed never lands.
    private var queued: [String: Int] = [:]
    private var nextTicket = 0
    /// Rows shown blank after a miss, to fill in when their bitmap lands.
    private var waiting: Set<String> = []
    private var generation = 0
    private var lastVisible: Range<Int>?
    private var lastCount = 0
    /// The content each kept bitmap was drawn from, to patch it when its
    /// images land.
    private var drawn: [String: (TimelineRow, RowGeometry)] = [:]
    /// Which media request keys each kept row still hasn't drawn; nil once a
    /// row's images are all baked into its bitmap.
    private var missingKeys: [String: Set<String>] = [:]
    /// Decoded images that arrived for a row and wait to be painted into its
    /// bitmap, held directly so cache eviction can't lose them before a patch.
    private var arrived: [String: [String: CGImage]] = [:]
    /// Rows that got another media update while a render was already in flight,
    /// so they patch again as soon as that render lands.
    private var needsRedraw: Set<String> = []
    /// Rows drawn without an image, by the image's request key.
    private var awaitingMedia: [String: Set<String>] = [:]
    /// The load for each request in `awaitingMedia`, cancelled once no kept
    /// row wants it.
    private var mediaLoads: [String: Task<Void, Never>] = [:]
    /// How far each kept row is from the screen, in the order its images
    /// should load (`distance`): rows on screen first, then onward in the
    /// scroll direction, then behind (#263).
    private var distances: [String: Int] = [:]
    /// The priority each request in `awaitingMedia` last had: the distance
    /// of the nearest row that wants it.
    private var mediaPriorities: [String: Int] = [:]
    /// Who this cache is to `MediaImages`, so moving its loads moves only
    /// its own priorities.
    private let caller = UUID()
    private let media: MediaImages

    init(media: MediaImages = .shared) {
        self.media = media
    }

    /// Drops every image when the width, scale, appearance or text size
    /// changes.
    func use(_ newEnvironment: RowEnvironment) {
        guard newEnvironment != environment else { return }
        environment = newEnvironment
        images.removeAll()
        queued.removeAll()
        waiting.removeAll()
        drawn.removeAll()
        missingKeys.removeAll()
        arrived.removeAll()
        needsRedraw.removeAll()
        mediaLoads.values.forEach { $0.cancel() }
        mediaLoads.removeAll()
        awaitingMedia.removeAll()
        mediaPriorities.removeAll()
        distances.removeAll()
        generation += 1
        lastVisible = nil
    }

    /// Drops the images of rows whose content changed. A row on screen keeps
    /// its old bitmap until the new one is ready.
    func invalidate(_ keys: [String], visible: Set<String>, rows: [String: (TimelineRow, RowGeometry)]) {
        guard let environment else { return }
        var urgent: [Job] = []
        for key in keys {
            queued[key] = nil
            missingKeys[key] = nil
            arrived[key] = nil
            needsRedraw.remove(key)
            if visible.contains(key), let (row, geometry) = rows[key] {
                waiting.insert(key)
                urgent.append(job(row, geometry))
            } else {
                images[key] = nil
                drawn[key] = nil
            }
        }
        if !urgent.isEmpty {
            render([urgent], environment: environment, urgent: true)
        }
        lastVisible = nil
    }

    /// Drops everything kept for rows that left the timeline or came back,
    /// so a merge key that returns with new content never shows its old
    /// bitmap.
    func forget(_ keys: [String]) {
        for key in keys {
            images[key] = nil
            queued[key] = nil
            waiting.remove(key)
            drawn[key] = nil
            missingKeys[key] = nil
            arrived[key] = nil
            needsRedraw.remove(key)
            distances[key] = nil
        }
        stopLoading(for: Set(keys))
        // The rows around the screen changed, so the next prefetch measures
        // them again even if the visible range didn't move (#263).
        lastVisible = nil
    }

    /// Bitmaps drawn before the timeline was on screen, for the environment
    /// it's in now. `rows` holds what each was drawn from.
    func seed(_ rendered: [RowImage], rows: [String: (TimelineRow, RowGeometry)]) {
        for image in rendered {
            guard let content = rows[image.key] else { continue }
            images[image.key] = image.image
            drawn[image.key] = content
            let stillMissing = Set(image.missing.map(\.key))
            missingKeys[image.key] = stillMissing.isEmpty ? nil : stillMissing
            loadMissing(image)
        }
    }

    func resetCounters() {
        misses = 0
    }

    /// Count a missing image until its patch has actually been drawn.
    func hasPendingMedia(for key: String) -> Bool {
        missingKeys[key] != nil
    }

    func image(for row: TimelineRow, geometry: RowGeometry) -> CGImage? {
        if let image = images[row.mergeKey] { return image }
        guard let environment else { return nil }
        misses += 1
        // Drawing here cost a frame at 120 Hz (224 misses in 19 s on an
        // iPhone 15 Pro Max), so render it now off main, even if a prefetch
        // lane already has it queued behind other rows.
        waiting.insert(row.mergeKey)
        render([[job(row, geometry)]], environment: environment, urgent: true)
        return nil
    }

    /// Call when the visible rows change. Evicts far rows and renders the
    /// rows around `visible` that aren't ready, nearest first.
    func prefetch(around visible: Range<Int>, in model: TimelineModel) {
        // A changed row count (rows inserted below the screen) is measured
        // again too, so new rows' images don't wait at the back.
        guard let environment, model.count > 0, visible != lastVisible || model.count != lastCount else { return }
        lastCount = model.count
        let down = visible.lowerBound >= (lastVisible?.lowerBound ?? 0)
        lastVisible = visible
        let count = model.count

        let budgeted = Self.keptRows(around: visible, down: down, count: count, budget: Self.byteBudget) { row in
            Self.bytes(width: model.geometries[row].width, height: model.geometries[row].height, scale: environment.scale)
        }
        let keptKeys = Set(budgeted.map { model.rows[$0].mergeKey })
        images = images.filter { keptKeys.contains($0.key) }
        drawn = drawn.filter { keptKeys.contains($0.key) }
        missingKeys = missingKeys.filter { keptKeys.contains($0.key) }
        arrived = arrived.filter { keptKeys.contains($0.key) }
        needsRedraw.formIntersection(keptKeys)
        // Renders still in flight for rows now out of range are dropped
        // when they land, since only a queued ticket's bitmap is kept.
        queued = queued.filter { keptKeys.contains($0.key) }
        stopLoading(for: Set(awaitingMedia.values.joined()).subtracting(keptKeys))

        let above = down ? Self.behind : Self.ahead
        let below = down ? Self.ahead : Self.behind
        let wanted = max(0, visible.lowerBound - above)..<min(count, visible.upperBound + below)
        func priority(_ row: Int) -> Int { Self.distance(row, visible: visible, down: down) }
        // Images already waiting move up or down the download queue with
        // their rows, so the rows coming on screen load first.
        distances = Dictionary(budgeted.map { (model.rows[$0].mergeKey, priority($0)) }, uniquingKeysWith: min)
        reprioritizeMedia()
        let jobs = wanted
            .filter { keptKeys.contains(model.rows[$0].mergeKey) }
            .filter { images[model.rows[$0].mergeKey] == nil && queued[model.rows[$0].mergeKey] == nil }
            .sorted { priority($0) < priority($1) }
            .map { job(model.rows[$0], model.geometries[$0]) }
        guard !jobs.isEmpty else { return }

        let batches = stride(from: 0, to: jobs.count, by: 4).map { Array(jobs[$0..<min($0 + 4, jobs.count)]) }
        render(batches, environment: environment, urgent: false)
    }

    /// How soon `row`'s images should load: the visible rows first, then
    /// onward in the scroll direction, then the rows behind. Lower is sooner.
    static func distance(_ row: Int, visible: Range<Int>, down: Bool) -> Int {
        if down {
            return row >= visible.lowerBound ? row - visible.lowerBound : ahead * 2 + visible.lowerBound - row
        }
        return row < visible.upperBound ? visible.upperBound - 1 - row : ahead * 2 + row - visible.upperBound
    }

    /// The priority of a load: its nearest wanting row's distance.
    private func mediaPriority(_ rows: Set<String>) -> Int {
        rows.compactMap { distances[$0] }.min() ?? Self.ahead * 4
    }

    private func reprioritizeMedia() {
        for (request, rows) in awaitingMedia {
            let priority = mediaPriority(rows)
            guard mediaPriorities[request] != priority else { continue }
            mediaPriorities[request] = priority
            media.prioritize(request, priority, caller: caller)
        }
    }

    /// The rows to keep bitmaps for, in the order they are wanted: the
    /// visible rows, then the prefetch window (onward in the scroll
    /// direction, then the few behind), then the rest of `keep`, onward
    /// first, until `budget` bytes are used. The visible rows are always
    /// included.
    static func keptRows(around visible: Range<Int>, down: Bool, count: Int, budget: Int,
                         bytes: (Int) -> Int) -> [Int] {
        let visible = visible.clamped(to: 0..<count)
        let above = down ? behind : ahead
        let below = down ? ahead : behind
        var order = Array(visible)
        // The prefetch window, onward first.
        let onward = down
            ? Array(visible.upperBound..<min(count, visible.upperBound + below))
            : Array((max(0, visible.lowerBound - above)..<visible.lowerBound).reversed())
        let back = down
            ? Array((max(0, visible.lowerBound - above)..<visible.lowerBound).reversed())
            : Array(visible.upperBound..<min(count, visible.upperBound + below))
        order += onward + back
        // Then the rest of `keep`, onward first.
        let windowLow = max(0, visible.lowerBound - above), windowHigh = min(count, visible.upperBound + below)
        let keptLow = max(0, visible.lowerBound - keep), keptHigh = min(count, visible.upperBound + keep)
        var up = windowLow - 1, downward = windowHigh
        while up >= keptLow || downward < keptHigh {
            if downward < keptHigh, down || up < keptLow { order.append(downward); downward += 1 }
            else if up >= keptLow { order.append(up); up -= 1 }
        }

        var used = 0
        var kept: [Int] = []
        for (index, row) in order.enumerated() {
            used += bytes(row)
            if index >= visible.count, used > budget { break }
            kept.append(row)
        }
        return kept
    }

    /// A row bitmap's size in bytes, at 4 bytes a pixel.
    static func bytes(width: CGFloat, height: CGFloat, scale: CGFloat) -> Int {
        Int((width * scale).rounded(.up)) * Int((height * scale).rounded(.up)) * 4
    }

    private struct Patch: @unchecked Sendable {
        var base: CGImage
        var missing: Set<String>
        var supplied: [String: CGImage]
    }

    private struct Job: Sendable {
        var row: TimelineRow
        var geometry: RowGeometry
        var ticket: Int
        var patch: Patch?
    }

    private struct Rendered: Sendable {
        var image: RowImage
        var job: Job
    }

    /// Loads the images a row was drawn without, then patches the rows that
    /// wanted each one, if they're still kept. A load that fails patches them
    /// once straight away, so a missing avatar turns into its monogram, and is
    /// tried again after its wait for as long as a kept row wants it, so a
    /// passing failure doesn't leave an image blank. Rows drawn meanwhile join
    /// the load already waiting rather than starting another, and already-drawn
    /// slots are never re-queried from the cache, so this can't loop.
    private func loadMissing(_ rendered: RowImage) {
        for request in rendered.missing {
            // An image that arrived while this render ran is already staged for
            // the follow-up patch; don't start another load for it.
            if arrived[rendered.key]?[request.key] != nil { continue }
            let alreadyLoading = awaitingMedia[request.key] != nil
            awaitingMedia[request.key, default: []].insert(rendered.key)
            let priority = mediaPriority(awaitingMedia[request.key] ?? [])
            guard !alreadyLoading else {
                // A nearer row now wants it too.
                if let last = mediaPriorities[request.key], priority < last {
                    mediaPriorities[request.key] = priority
                    media.prioritize(request.key, priority, caller: caller)
                }
                continue
            }
            mediaPriorities[request.key] = priority
            let generation = self.generation
            // Held weakly, so a cache that is let go while an image keeps
            // failing stops trying after its current wait.
            mediaLoads[request.key] = Task { [weak self, media = self.media, caller = self.caller] in
                var drewFailure = false
                while true {
                    let priority = self?.mediaPriorities[request.key] ?? priority
                    let image = await media.load(request, priority: priority, caller: caller)
                    guard let wait = self?.landed(request, image: image, generation: generation, drewFailure: &drewFailure)
                    else { return }
                    try? await Task.sleep(for: max(wait, .milliseconds(100)))
                    if Task.isCancelled { return }
                }
            }
        }
    }

    /// Handles one attempt at `request`: patches its rows, and returns how
    /// long to wait before trying again, or nil when it's done.
    private func landed(_ request: MediaRequest, image: CGImage?, generation: Int, drewFailure: inout Bool) -> Duration? {
        guard generation == self.generation, !Task.isCancelled else { return nil }
        if image == nil, let wait = media.retryWait(for: request) {
            if !drewFailure, let keys = awaitingMedia[request.key] {
                drewFailure = true
                redraw(keys)
            }
            return wait
        }
        mediaLoads[request.key] = nil
        mediaPriorities[request.key] = nil
        guard let keys = awaitingMedia.removeValue(forKey: request.key) else { return nil }
        if let image {
            for key in keys where missingKeys[key]?.contains(request.key) == true {
                arrived[key, default: [:]][request.key] = image
            }
            redraw(keys)
        } else if media.hasFailed(request) {
            redraw(keys)
        }
        return nil
    }

    /// Takes `keys` off the loads they were waiting for (except any in
    /// `keeping`), and cancels each load no kept row wants any more, so a fast
    /// scroll doesn't leave a backlog of downloads for rows far behind.
    private func stopLoading(for keys: Set<String>, keeping: Set<String> = []) {
        guard !keys.isEmpty else { return }
        for (request, rows) in awaitingMedia where !keeping.contains(request) && !rows.isDisjoint(with: keys) {
            let remaining = rows.subtracting(keys)
            if remaining.isEmpty {
                awaitingMedia[request] = nil
                mediaPriorities[request] = nil
                mediaLoads.removeValue(forKey: request)?.cancel()
            } else {
                awaitingMedia[request] = remaining
            }
        }
    }

    private func redraw(_ keys: Set<String>) {
        guard let environment else { return }
        var jobs: [Job] = []
        for key in keys {
            guard let base = images[key], let missing = missingKeys[key], !missing.isEmpty,
                  let (row, geometry) = drawn[key] else { continue }
            guard queued[key] == nil else {
                needsRedraw.insert(key)
                continue
            }
            // Fills the cell in if the row is on screen.
            waiting.insert(key)
            let patch = Patch(base: base, missing: missing, supplied: arrived[key] ?? [:])
            jobs.append(job(row, geometry, patch: patch))
        }
        guard !jobs.isEmpty else { return }
        render(stride(from: 0, to: jobs.count, by: 4).map { Array(jobs[$0..<min($0 + 4, jobs.count)]) },
               environment: environment, urgent: false)
    }

    /// A render request for `row`; it supersedes any earlier one.
    private func job(_ row: TimelineRow, _ geometry: RowGeometry, patch: Patch? = nil) -> Job {
        nextTicket += 1
        queued[row.mergeKey] = nextTicket
        return Job(row: row, geometry: geometry, ticket: nextTicket, patch: patch)
    }

    /// Renders batches on several cores at once, in order, and stores them.
    private func render(_ batches: [[Job]], environment: RowEnvironment, urgent: Bool) {
        let generation = self.generation
        let lanes = max(2, ProcessInfo.processInfo.activeProcessorCount - 2)
        let media = self.media
        Task {
            await withTaskGroup(of: [Rendered].self) { group in
                var next = 0
                func startNext() {
                    guard next < batches.count else { return }
                    let batch = batches[next]
                    next += 1
                    group.addTask(priority: urgent ? .high : .userInitiated) {
                        batch.compactMap { job in
                            let rendered: RowImage? = if let patch = job.patch {
                                RowRenderer.patch(patch.base, row: job.row, geometry: job.geometry, in: environment,
                                                  missing: patch.missing, supplied: patch.supplied, media: media)
                            } else {
                                RowRenderer.render(job.row, geometry: job.geometry, in: environment, media: media)
                            }
                            return rendered.map { Rendered(image: $0, job: job) }
                        }
                    }
                }
                for _ in 0..<lanes { startNext() }
                for await rendered in group {
                    if generation == self.generation {
                        for result in rendered where queued[result.image.key] == result.job.ticket {
                            let key = result.image.key
                            queued[key] = nil
                            images[key] = result.image.image
                            drawn[key] = (result.job.row, result.job.geometry)
                            let stillMissing = Set(result.image.missing.map(\.key))
                            if stillMissing.isEmpty {
                                missingKeys[key] = nil
                                arrived[key] = nil
                                needsRedraw.remove(key)
                            } else {
                                missingKeys[key] = stillMissing
                                if var staged = arrived[key] {
                                    staged = staged.filter { stillMissing.contains($0.key) }
                                    arrived[key] = staged.isEmpty ? nil : staged
                                }
                            }
                            stopLoading(for: [key], keeping: stillMissing)
                            if waiting.remove(key) != nil { onReady?(key) }
                            loadMissing(result.image)
                            if needsRedraw.remove(key) != nil { redraw([key]) }
                        }
                    }
                    startNext()
                }
            }
        }
    }
}
