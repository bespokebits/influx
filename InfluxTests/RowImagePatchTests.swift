import CoreGraphics
#if os(iOS)
import UIKit
#endif
import Foundation
import ImageIO
import os
import Testing
import InfluxKit
@testable import Influx

/// Already-drawn images stay drawn when later images on the same row arrive
/// or fail, even when the decoded-image cache evicts them (#360).
@Suite struct RowImagePatchTests {
    private static let environment = RowEnvironment(width: 600, scale: 2, dark: true, typography: Typography(scale: 1))

    /// A solid-color `CGImage` and its PNG bytes.
    private static func solidImage(width: Int = 64, height: Int = 64, r: CGFloat, g: CGFloat, b: CGFloat) throws -> (CGImage, Data) {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return (image, data as Data)
    }

    /// Reads the sRGB pixel `(r, g, b)` at point `point` (top-left coordinates)
    /// in a rendered row bitmap.
    private static func rgb(at point: CGPoint, in image: CGImage, scale: CGFloat) throws -> (UInt8, UInt8, UInt8) {
        let px = min(max(Int((point.x * scale).rounded()), 0), image.width - 1)
        let py = min(max(Int((point.y * scale).rounded()), 0), image.height - 1)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var pixel: [UInt8] = [0, 0, 0, 0]
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // Draw the image shifted so `(px, py)` (top-left) lands on the 1x1 pixel.
        let originY = -(image.height - 1 - py)
        context.draw(image, in: CGRect(x: -px, y: originY, width: image.width, height: image.height))
        return (pixel[0], pixel[1], pixel[2])
    }

    /// Raw RGBA bytes of `image`, for exact comparison.
    private static func rgbaBytes(of image: CGImage) throws -> Data {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = Data(count: image.width * image.height * 4)
        let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        #expect(ok)
        return bytes
    }

    private static func fourImageRow(mergeKey: String = "row-1", prefix: String = "https://example.com/p1") async throws -> TimelineRow {
        let store = try InfluxStore.inMemory()
        let source = Source(id: "src:1", kind: .sammyFeed, accountID: "a@example.com", title: "Feed", colorIndex: 0)
        try await store.save(sources: [source])
        let media = (1...4).compactMap { index in
            Item.Media(kind: .image, url: "\(prefix)/img\(index).png", width: 800, height: 600)
        }
        try await store.insert([Item(
            sourceID: source.id, remoteID: mergeKey, kind: .post, mergeKey: mergeKey,
            authorName: "Author", authorHandle: "@author.example.com", authorAvatar: "\(prefix)/avatar.png",
            body: "A post with four photos and an avatar.",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_100),
            media: media
        )])
        return try #require(try await store.rows().first)
    }

    @Test func stalledVisiblePictureRetriesBeforeTheOriginalWouldArrive() async throws {
        let (_, bytes) = try Self.solidImage(r: 1, g: 0, b: 0)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let media = MediaImages { _ in
            let number = attempts.withLock { $0 += 1; return $0 }
            do { try await Task.sleep(for: number == 1 ? .seconds(16) : .milliseconds(100)) }
            catch { return nil }
            return bytes
        }
        let request = MediaRequest(url: "https://example.com/photo.jpg", pixels: 64)
        let start = ContinuousClock.now
        let image = await media.loadViewer(request)
        let elapsed = ContinuousClock.now - start
        #expect(image != nil)
        #expect(elapsed < .seconds(10))
        #expect(attempts.withLock { $0 } == 2)
        #expect(media.image(for: request) != nil)
    }

    @MainActor
    @Test func leavingTheViewerDoesNotRetryOrRecordFailure() async throws {
        let started = Gate()
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let media = MediaImages { _ in
            attempts.withLock { $0 += 1 }
            started.open()
            try? await Task.sleep(for: .seconds(5))
            return nil
        }
        let request = MediaRequest(url: "https://example.com/photo.jpg", pixels: 64)
        let load = Task { await media.loadViewer(request) }
        await started.wait()
        load.cancel()
        #expect(await load.value == nil)
        #expect(attempts.withLock { $0 } == 1)
        #expect(!media.hasFailed(request))
    }

    #if os(iOS)
    @MainActor
    @Test func neighboursWaitForSuccessAndRetryBypassesFailureDelay() async throws {
        let (_, bytes) = try Self.solidImage(r: 1, g: 0, b: 0)
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let images = MediaImages { request in
            let count = calls.withLock { $0.append(request.url); return $0.count }
            return count <= 2 ? nil : bytes
        }
        let items = (0..<3).compactMap {
            Item.Media(kind: .image, url: "sammy-media:reader@example.com/feed/picture-\($0)", width: 64, height: 64)
        }
        let pictures = try #require(PostPictures(in: items, openedAt: 1))
        let pages = PicturePages(pictures, images: images, onTap: {}, onTurn: { _ in })
        let current = try #require(pages.current)
        #expect(current.status.configuration?.showsActivityIndicator == true)
        try await waitUntil { current.status.configuration?.title != nil }
        #expect(current.status.configuration?.title == "Can’t reach the feed server. Try again")
        #expect(calls.withLock { $0 } == [items[1].url, items[1].url])
        current.status.sendActions(for: .touchUpInside)
        try await waitUntil { calls.withLock { $0.count == 5 } }
        #expect(current.picture.imageView.image != nil)
        #expect(current.status.superview == nil)
        #expect(calls.withLock { $0[2] } == items[1].url)
        #expect(Set(calls.withLock { $0.suffix(2) }) == [items[0].url, items[2].url])
    }
    #endif

    // MARK: - DecodedImageCache LRU

    @Test func lruCacheEvictsLeastRecentlyUsedAndRefreshesOnRead() throws {
        let (a, _) = try Self.solidImage(width: 8, height: 8, r: 1, g: 0, b: 0)
        let (b, _) = try Self.solidImage(width: 8, height: 8, r: 0, g: 1, b: 0)
        let (c, _) = try Self.solidImage(width: 8, height: 8, r: 0, g: 0, b: 1)
        let cache = DecodedImageCache(costLimit: 200)
        cache.store(a, for: "a", cost: 100)
        cache.store(b, for: "b", cost: 100)
        #expect(cache.totalCost == 200)
        // Touching "a" makes "b" the least recently used.
        #expect(cache.image(for: "a") != nil)
        cache.store(c, for: "c", cost: 100)
        #expect(cache.image(for: "a") != nil)
        #expect(cache.image(for: "b") == nil)
        #expect(cache.image(for: "c") != nil)
        #expect(cache.totalCost == 200)
        // An entry larger than the limit is skipped without evicting others.
        cache.store(b, for: "huge", cost: 500)
        #expect(cache.image(for: "huge") == nil)
        #expect(cache.count == 2)
        // Trimming drops from the least-recently-used end.
        cache.trim(to: 100)
        #expect(cache.count == 1)
        #expect(cache.totalCost == 100)
        cache.removeAll()
        #expect(cache.count == 0)
        #expect(cache.totalCost == 0)
    }

    // MARK: - RowRenderer.patch

    @Test func patchingOneSlotAtATimeMatchesFullRenderEvenAfterCacheClears() async throws {
        let row = try await Self.fourImageRow()
        let geometry = RowLayout.geometry(for: row, in: Self.environment)
        let colors: [String: (CGFloat, CGFloat, CGFloat)] = [
            "https://example.com/p1/avatar.png": (0.9, 0.2, 0.2),
            "https://example.com/p1/img1.png": (0.1, 0.8, 0.2),
            "https://example.com/p1/img2.png": (0.1, 0.3, 0.9),
            "https://example.com/p1/img3.png": (0.9, 0.8, 0.1),
            "https://example.com/p1/img4.png": (0.8, 0.2, 0.8),
        ]
        var payloads: [String: Data] = [:]
        for (url, rgb) in colors {
            payloads[url] = try Self.solidImage(width: 64, height: 64, r: rgb.0, g: rgb.1, b: rgb.2).1
        }
        let dataByURL = payloads

        // Reference full render with every image loaded in a roomy cache.
        let fullMedia = MediaImages(costLimit: MediaImages.costLimit) { request in dataByURL[request.url] }
        let initialMissing = try #require(RowRenderer.render(row, geometry: geometry, in: Self.environment, media: fullMedia)).missing
        #expect(initialMissing.count == 5)
        for request in initialMissing {
            #expect(await fullMedia.load(request) != nil)
        }
        let expected = try #require(RowRenderer.render(row, geometry: geometry, in: Self.environment, media: fullMedia))
        #expect(expected.missing.isEmpty)

        // Incremental patching with a zero-byte cache: every image is evicted
        // immediately after load, and each patch receives only the newly
        // landed image directly.
        let tinyMedia = MediaImages(costLimit: 0) { request in dataByURL[request.url] }
        var current = try #require(RowRenderer.render(row, geometry: geometry, in: Self.environment, media: tinyMedia))
        #expect(current.missing.count == 5)
        for request in initialMissing {
            let loaded = try #require(await tinyMedia.load(request))
            #expect(tinyMedia.image(for: request) == nil)
            let remaining = Set(current.missing.map(\.key))
            current = try #require(RowRenderer.patch(
                current.image, row: row, geometry: geometry, in: Self.environment,
                missing: remaining, supplied: [request.key: loaded], media: tinyMedia
            ))
        }
        #expect(current.missing.isEmpty)
        #expect(try Self.rgbaBytes(of: current.image) == Self.rgbaBytes(of: expected.image))
    }

    // MARK: - RowImageCache anti-blinking regression

    @MainActor
    @Test func evictedDecodedImagesNeverBlinkOrRefetchOnMultiImageRow() async throws {
        let row = try await Self.fourImageRow()
        let geometry = RowLayout.geometry(for: row, in: Self.environment)
        let colors: [String: (CGFloat, CGFloat, CGFloat)] = [
            "https://example.com/p1/avatar.png": (0.9, 0.1, 0.1),
            "https://example.com/p1/img1.png": (0.1, 0.85, 0.1),
            "https://example.com/p1/img2.png": (0.1, 0.2, 0.9),
            "https://example.com/p1/img3.png": (0.9, 0.85, 0.1),
            "https://example.com/p1/img4.png": (0.85, 0.1, 0.85),
        ]
        var payloads: [String: Data] = [:]
        for (url, rgb) in colors {
            payloads[url] = try Self.solidImage(width: 64, height: 64, r: rgb.0, g: rgb.1, b: rgb.2).1
        }
        let dataByURL = payloads
        let counts = OSAllocatedUnfairLock(initialState: [String: Int]())

        // Stagger arrivals so each image lands on its own patch pass, and set
        // costLimit = 0 so every decoded image is immediately absent from the
        // cache (worst-case eviction).
        let order = [
            "https://example.com/p1/img1.png",
            "https://example.com/p1/img2.png",
            "https://example.com/p1/img3.png",
            "https://example.com/p1/img4.png",
            "https://example.com/p1/avatar.png",
        ]
        let gates = Dictionary(uniqueKeysWithValues: order.map { ($0, Gate()) })
        let media = MediaImages(costLimit: 0) { request in
            counts.withLock { $0[request.url, default: 0] += 1 }
            if let gate = gates[request.url] { await gate.wait() }
            return dataByURL[request.url]
        }

        let cache = RowImageCache(media: media)
        cache.use(Self.environment)

        // Track every rendered bitmap delivered to the cell and verify that
        // once a slot shows its real color, it never reverts to wash.
        var snapshots: [CGImage] = []
        cache.onReady = { _ in
            if let img = cache.image(for: row, geometry: geometry) {
                snapshots.append(img)
            }
        }

        // First access misses and triggers the initial blank-wash render.
        #expect(cache.image(for: row, geometry: geometry) == nil)
        try await waitUntil { snapshots.count >= 1 }
        #expect(cache.hasPendingMedia(for: row.mergeKey))

        // Release each image one by one, letting its patch land before the next.
        for (step, url) in order.enumerated() {
            let before = snapshots.count
            gates[url]?.open()
            try await waitUntil { snapshots.count > before }
            #expect(cache.hasPendingMedia(for: row.mergeKey) == (step < order.count - 1))
            let latest = try #require(snapshots.last)
            // Every slot released up through `step` must show its color now.
            for doneIndex in 0...step {
                let doneURL = order[doneIndex]
                let samplePoint: CGPoint
                if doneURL.hasSuffix("avatar.png") {
                    samplePoint = CGPoint(x: geometry.avatar.midX, y: geometry.avatar.midY)
                } else {
                    let frame = geometry.media[doneIndex]
                    samplePoint = CGPoint(x: frame.midX, y: frame.midY)
                }
                let (r, g, b) = try Self.rgb(at: samplePoint, in: latest, scale: Self.environment.scale)
                let expected = try #require(colors[doneURL])
                #expect(abs(Int(r) - Int((expected.0 * 255).rounded())) <= 4)
                #expect(abs(Int(g) - Int((expected.1 * 255).rounded())) <= 4)
                #expect(abs(Int(b) - Int((expected.2 * 255).rounded())) <= 4)
            }
        }

        // Give the run loop a moment to ensure no spurious re-downloads start.
        try await Task.sleep(for: .milliseconds(100))
        let fetchCounts = counts.withLock { $0 }
        for url in order {
            #expect(fetchCounts[url] == 1)
        }
    }

    @MainActor
    @Test func concurrentImageArrivalsWhilePatchingAllLandWithoutRefetching() async throws {
        let row = try await Self.fourImageRow(mergeKey: "row-burst", prefix: "https://example.com/p2")
        let geometry = RowLayout.geometry(for: row, in: Self.environment)
        let colors: [String: (CGFloat, CGFloat, CGFloat)] = [
            "https://example.com/p2/avatar.png": (0.9, 0.1, 0.1),
            "https://example.com/p2/img1.png": (0.1, 0.85, 0.1),
            "https://example.com/p2/img2.png": (0.1, 0.2, 0.9),
            "https://example.com/p2/img3.png": (0.9, 0.85, 0.1),
            "https://example.com/p2/img4.png": (0.85, 0.1, 0.85),
        ]
        var payloads: [String: Data] = [:]
        for (url, rgb) in colors {
            payloads[url] = try Self.solidImage(width: 64, height: 64, r: rgb.0, g: rgb.1, b: rgb.2).1
        }
        let dataByURL = payloads
        let counts = OSAllocatedUnfairLock(initialState: [String: Int]())
        let burst = Gate()

        let media = MediaImages(costLimit: 0) { request in
            counts.withLock { $0[request.url, default: 0] += 1 }
            await burst.wait()
            return dataByURL[request.url]
        }

        let cache = RowImageCache(media: media)
        cache.use(Self.environment)
        var latest: CGImage?
        cache.onReady = { _ in latest = cache.image(for: row, geometry: geometry) }

        #expect(cache.image(for: row, geometry: geometry) == nil)
        try await waitUntil { counts.withLock { $0.count == 5 } }

        // Release all five simultaneously so multiple arrivals hit while a
        // patch is already in flight.
        burst.open()
        try await waitUntil {
            guard let img = latest else { return false }
            let checks: [(CGPoint, (CGFloat, CGFloat, CGFloat))] = [
                (CGPoint(x: geometry.avatar.midX, y: geometry.avatar.midY), (0.9, 0.1, 0.1)),
                (CGPoint(x: geometry.media[0].midX, y: geometry.media[0].midY), (0.1, 0.85, 0.1)),
                (CGPoint(x: geometry.media[1].midX, y: geometry.media[1].midY), (0.1, 0.2, 0.9)),
                (CGPoint(x: geometry.media[2].midX, y: geometry.media[2].midY), (0.9, 0.85, 0.1)),
                (CGPoint(x: geometry.media[3].midX, y: geometry.media[3].midY), (0.85, 0.1, 0.85)),
            ]
            return checks.allSatisfy { point, rgb in
                guard let (r, g, b) = try? Self.rgb(at: point, in: img, scale: Self.environment.scale) else { return false }
                return abs(Int(r) - Int((rgb.0 * 255).rounded())) <= 4
                    && abs(Int(g) - Int((rgb.1 * 255).rounded())) <= 4
                    && abs(Int(b) - Int((rgb.2 * 255).rounded())) <= 4
            }
        }

        try await Task.sleep(for: .milliseconds(100))
        let fetchCounts = counts.withLock { $0 }
        for url in colors.keys {
            #expect(fetchCounts[url] == 1)
        }
    }

    @Test func failedAvatarMonogramPatchLeavesAlreadyDrawnMediaIntact() async throws {
        let row = try await Self.fourImageRow(mergeKey: "row-avatar-fail", prefix: "https://example.com/p3")
        let geometry = RowLayout.geometry(for: row, in: Self.environment)
        let photoColor: (CGFloat, CGFloat, CGFloat) = (0.1, 0.85, 0.2)
        let avatarColor: (CGFloat, CGFloat, CGFloat) = (0.1, 0.2, 0.9)
        let (_, photoData) = try Self.solidImage(width: 64, height: 64, r: photoColor.0, g: photoColor.1, b: photoColor.2)
        let (_, avatarData) = try Self.solidImage(width: 64, height: 64, r: avatarColor.0, g: avatarColor.1, b: avatarColor.2)

        let failAvatar = OSAllocatedUnfairLock(initialState: true)
        let media = MediaImages(costLimit: 0) { request in
            if request.avatar {
                return failAvatar.withLock { $0 } ? nil : avatarData
            }
            return photoData
        }

        // Initial render: all 5 slots missing.
        var current = try #require(RowRenderer.render(row, geometry: geometry, in: Self.environment, media: media))
        let avatarRequest = try #require(current.missing.first { $0.avatar })
        let photoRequests = current.missing.filter { !$0.avatar }
        #expect(photoRequests.count == 4)

        // Load and patch the 4 photos (cache evicts each immediately).
        for request in photoRequests {
            let loaded = try #require(await media.load(request))
            current = try #require(RowRenderer.patch(
                current.image, row: row, geometry: geometry, in: Self.environment,
                missing: Set(current.missing.map(\.key)), supplied: [request.key: loaded], media: media
            ))
        }
        #expect(current.missing.map(\.key) == [avatarRequest.key])

        // Avatar fails first load -> patch turns wash circle into source-color
        // monogram without touching any of the 4 drawn photos.
        #expect(await media.load(avatarRequest) == nil)
        #expect(media.hasFailed(avatarRequest))
        current = try #require(RowRenderer.patch(
            current.image, row: row, geometry: geometry, in: Self.environment,
            missing: Set(current.missing.map(\.key)), media: media
        ))
        #expect(current.missing.map(\.key) == [avatarRequest.key])
        for frame in geometry.media {
            let (r, g, b) = try Self.rgb(at: CGPoint(x: frame.midX, y: frame.midY), in: current.image, scale: Self.environment.scale)
            #expect(abs(Int(r) - Int((photoColor.0 * 255).rounded())) <= 4)
            #expect(abs(Int(g) - Int((photoColor.1 * 255).rounded())) <= 4)
            #expect(abs(Int(b) - Int((photoColor.2 * 255).rounded())) <= 4)
        }

        // Later avatar succeeds -> patch replaces monogram with real avatar,
        // still leaving all 4 photos untouched.
        failAvatar.withLock { $0 = false }
        let (avatarImage, _) = try Self.solidImage(width: 64, height: 64, r: avatarColor.0, g: avatarColor.1, b: avatarColor.2)
        current = try #require(RowRenderer.patch(
            current.image, row: row, geometry: geometry, in: Self.environment,
            missing: Set(current.missing.map(\.key)), supplied: [avatarRequest.key: avatarImage], media: media
        ))
        #expect(current.missing.isEmpty)
        let (ar, ag, ab) = try Self.rgb(at: CGPoint(x: geometry.avatar.midX, y: geometry.avatar.midY),
                                        in: current.image, scale: Self.environment.scale)
        #expect(abs(Int(ar) - Int((avatarColor.0 * 255).rounded())) <= 4)
        #expect(abs(Int(ag) - Int((avatarColor.1 * 255).rounded())) <= 4)
        #expect(abs(Int(ab) - Int((avatarColor.2 * 255).rounded())) <= 4)
        for frame in geometry.media {
            let (r, g, b) = try Self.rgb(at: CGPoint(x: frame.midX, y: frame.midY), in: current.image, scale: Self.environment.scale)
            #expect(abs(Int(r) - Int((photoColor.0 * 255).rounded())) <= 4)
            #expect(abs(Int(g) - Int((photoColor.1 * 255).rounded())) <= 4)
            #expect(abs(Int(b) - Int((photoColor.2 * 255).rounded())) <= 4)
        }
    }

    @MainActor
    private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                Issue.record("Timed out waiting for row image update")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// One-shot async barrier for deterministic arrival ordering in tests.
private final class Gate: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (opened: false, waiters: [CheckedContinuation<Void, Never>]()))

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadyOpen = state.withLock { current -> Bool in
                if current.opened { return true }
                current.waiters.append(continuation)
                return false
            }
            if alreadyOpen { continuation.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { current -> [CheckedContinuation<Void, Never>] in
            guard !current.opened else { return [] }
            current.opened = true
            let list = current.waiters
            current.waiters.removeAll()
            return list
        }
        for waiter in waiters { waiter.resume() }
    }
}
