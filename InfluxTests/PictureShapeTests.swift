import CoreGraphics
import Foundation
import ImageIO
import Testing
import InfluxKit
@testable import Influx

/// Timeline rows with pictures of every awkward shape, drawn from made-up
/// files at the widths of an iPhone, an iPad and a Mac window. Each sheet is
/// attached to the test and written to its temporary folder, whose path the
/// test prints.
@Suite struct PictureShapes {
    struct Shape: Sendable {
        let name: String
        /// Each picture's size, in pixels.
        let sizes: [[Int]]
        var kind = Item.Media.Kind.image
        /// Where the picture is shown.
        var place = Place.post
        /// Whether all of the first picture shows; nil where that depends
        /// on the width.
        var whole: Bool? = true
        /// The widths it is cut at even so.
        var cutAt: Set<String> = []
    }

    #if os(macOS)
    private static let portraitIsWhole: Bool? = true
    #else
    private static let portraitIsWhole: Bool? = nil
    #endif

    enum Place { case post, card, quote }

    private static let shapes = [
        Shape(name: "Small and tall, 106 by 300", sizes: [[106, 300]]),
        Shape(name: "A phone's screenshot, 1170 by 2532", sizes: [[1170, 2532]]),
        Shape(name: "A long strip, 400 by 6000", sizes: [[400, 6000]], whole: false),
        Shape(name: "Small and wide, 300 by 120", sizes: [[300, 120]]),
        Shape(name: "A banner, 1500 by 200", sizes: [[1500, 200]]),
        // A size this small may be only a ratio, so it fills the column
        // (`MediaGrid.leastStatedSide`), and in a wide window is cut to height.
        Shape(name: "Tiny, 40 by 30", sizes: [[40, 30]], cutAt: ["mac-wide"]),
        Shape(name: "Large, 1600 by 900", sizes: [[1600, 900]]),
        Shape(name: "A portrait photo, 1500 by 2000", sizes: [[1500, 2000]], whole: portraitIsWhole),
        Shape(name: "Two, one of them small", sizes: [[106, 300], [1600, 1200]], whole: nil),
        Shape(name: "Four, two of them small", sizes: [[106, 300], [1600, 1200], [1170, 2532], [150, 90]], whole: nil),
        Shape(name: "Two phone screenshots", sizes: [[1170, 2532], [1170, 2532]]),
        Shape(name: "A portrait photo and a phone screenshot", sizes: [[1500, 2000], [1170, 2532]]),
        Shape(name: "Two small, tall pictures", sizes: [[106, 300], [90, 240]]),
        Shape(name: "A tall video, 1080 by 1920", sizes: [[1080, 1920]], kind: .video),
        Shape(name: "A small GIF, 220 by 160", sizes: [[220, 160]], kind: .gif),
        Shape(name: "A link with a small picture, 160 by 90", sizes: [[160, 90]], place: .card, whole: nil),
        Shape(name: "A link with a large picture, 1200 by 630", sizes: [[1200, 630]], place: .card, whole: nil),
        Shape(name: "A quote with a small, tall picture", sizes: [[106, 300]], place: .quote, whole: nil),
        Shape(name: "A quote with a phone screenshot", sizes: [[1170, 2532]], place: .quote, whole: nil),
    ]

    #if os(macOS)
    private static let widths: [(String, CGFloat, CGFloat)] = [("mac-medium", 760, 2), ("mac-wide", 1100, 2)]
    #else
    private static let widths: [(String, CGFloat, CGFloat)] = [("iphone", 390, 3), ("ipad", 700, 2)]
    #endif

    @Test(arguments: [false, true])
    func draw(dark: Bool) async throws {
        let media = MediaImages { request in Self.file(for: request.url) }
        let rows = try await Self.rows()
        #expect(rows.count == Self.shapes.count)
        for (name, width, scale) in Self.widths {
            let environment = RowEnvironment(width: width, scale: scale, dark: dark, typography: Typography(scale: 1))
            var drawn: [CGImage] = []
            for (row, shape) in zip(rows, Self.shapes) {
                let geometry = RowLayout.geometry(for: row, in: environment)
                // The first drawing names the pictures it lacks.
                let first = try #require(RowRenderer.render(row, geometry: geometry, in: environment, media: media))
                for request in first.missing { _ = await media.load(request) }
                let image = try #require(RowRenderer.render(row, geometry: geometry, in: environment, media: media)).image
                drawn.append(image)

                // The made-up files have a red top and a blue bottom, so a
                // picture that shows whole has both inside its frame.
                guard var whole = shape.whole else { continue }
                if shape.cutAt.contains(name) { whole = false }
                let frame = try #require(geometry.media.first)
                let column = try Self.column(at: frame.midX * scale, in: image)
                let inside = column[Int(frame.minY * scale)..<min(Int(frame.maxY * scale), column.count)]
                let top = inside.contains { $0.0 > 180 && $0.1 < 90 && $0.2 < 90 }
                let bottom = inside.contains { $0.0 < 90 && $0.1 < 90 && $0.2 > 180 }
                #expect((top && bottom) == whole, "\(shape.name) at \(name)")
            }
            try Self.record(drawn, "pictures-\(name)-\(dark ? "dark" : "light")")
        }
    }

    // MARK: - Made-up posts and files

    private static func rows() async throws -> [TimelineRow] {
        let store = try InfluxStore.inMemory()
        let source = Source(id: "src:1", kind: .sammyFeed, accountID: "a@example.com", title: "Feed", colorIndex: 0)
        try await store.save(sources: [source])
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        try await store.insert(shapes.enumerated().map { index, shape in
            let date = start.addingTimeInterval(Double(index) * 60)
            let media = shape.sizes.enumerated().compactMap { place, size in
                let file = "https://example.com/\(index)-\(place)/\(size[0])x\(size[1]).png"
                return Item.Media(kind: shape.kind, url: shape.kind == .image ? file : "https://example.com/\(index).mp4",
                                  previewURL: shape.kind == .image ? nil : file, width: size[0], height: size[1])
            }
            var item = Item(
                sourceID: source.id, remoteID: "\(index)", kind: .post, mergeKey: "row-\(index)",
                authorName: "Ines Moreau", authorHandle: "@ines", body: shape.name,
                publishedAt: date, fetchedAt: date
            )
            switch shape.place {
            case .post: item.media = media
            case .card:
                item.linkCard = Item.LinkCard(url: "https://example.com/\(index)", site: "example.com", title: "A page somebody linked to",
                                              summary: "What the page says about itself.", image: media.first)
            case .quote:
                item.quote = Item.Quote(mergeKey: "quoted-\(index)", url: "https://example.com/quoted/\(index)", authorName: "Riverside Trust",
                                        authorHandle: "@trust", body: "The boardwalk works finish this week.", image: media.first)
            }
            return item
        })
        return try await store.rows()
    }

    /// The file at `url`, whose name gives its size: a list on paper with a
    /// red band along the top and a blue one along the bottom.
    private static func file(for url: String) -> Data? {
        let name = url.split(separator: "/").last?.split(separator: ".").first ?? ""
        let sides = name.split(separator: "x").compactMap { Int($0) }
        guard sides.count == 2, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: sides[0], height: sides[1], bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        let width = CGFloat(sides[0]), height = CGFloat(sides[1])
        func fill(_ rect: CGRect, _ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) {
            context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
            context.fill(rect)
        }
        fill(CGRect(x: 0, y: 0, width: width, height: height), 0.93, 0.9, 0.82)
        // Rows of a list, as tall as a tenth of the short side.
        let unit = min(width, height) / 10
        for line in stride(from: unit * 2, to: height - unit * 2, by: unit * 2) {
            fill(CGRect(x: unit, y: line, width: width * 0.6, height: unit * 0.6), 0.35, 0.4, 0.38)
            fill(CGRect(x: width - unit * 2, y: line, width: unit, height: unit * 0.6), 0.2, 0.55, 0.35)
        }
        let band = max(height * 0.06, 3)
        fill(CGRect(x: 0, y: height - band, width: width, height: band), 0.85, 0.15, 0.15)
        fill(CGRect(x: 0, y: 0, width: width, height: band), 0.15, 0.2, 0.85)
        guard let image = context.makeImage() else { return nil }
        return png(image)
    }

    // MARK: - Reading and keeping pictures

    /// The column of pixels at `x`, top first, as red, green and blue.
    private static func column(at x: CGFloat, in image: CGImage) throws -> [(UInt8, UInt8, UInt8)] {
        let strip = try #require(image.cropping(to: CGRect(x: Int(x), y: 0, width: 1, height: image.height)))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: image.height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(data: buffer.baseAddress, width: 1, height: image.height, bitsPerComponent: 8, bytesPerRow: 4,
                                                 space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(strip, in: CGRect(x: 0, y: 0, width: 1, height: image.height))
        }
        return (0..<image.height).map { (bytes[$0 * 4], bytes[$0 * 4 + 1], bytes[$0 * 4 + 2]) }
    }

    /// Stacks the rows into one sheet, as the timeline shows them.
    private static func record(_ rows: [CGImage], _ name: String) throws {
        let width = try #require(rows.map(\.width).max()), height = rows.map(\.height).reduce(0, +)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        var top = height
        for row in rows {
            top -= row.height
            context.draw(row, in: CGRect(x: 0, y: top, width: row.width, height: row.height))
        }
        let data = try #require(context.makeImage().flatMap(png))
        Attachment.record(data, named: "\(name).png")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("picture-shapes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(name).png")
        try data.write(to: file)
        print("picture shapes: \(file.path)")
    }

    private static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
