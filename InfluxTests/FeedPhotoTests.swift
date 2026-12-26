import CoreGraphics
import Foundation
import ImageIO
import InfluxKit
import Testing
import UniformTypeIdentifiers
@testable import Influx

@Suite struct FeedPhotoTests {
    /// A landscape with a red middle square and blue side strips.
    private func sample() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 800, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 400))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 200, y: 0, width: 400, height: 400))
        let buffer = NSMutableData()
        let output = try #require(CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil))
        let tags: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 1.5, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Sample camera"]
        ]
        CGImageDestinationAddImage(output, try #require(context.makeImage()), tags as CFDictionary)
        try #require(CGImageDestinationFinalize(output))
        return buffer as Data
    }

    private func metadata(_ bytes: Data) throws -> [CFString: Any] {
        let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    @Test func importsOnlySmallSquarePixels() async throws {
        let input = try sample()
        let before = try metadata(input)
        #expect(before[kCGImagePropertyGPSDictionary] != nil)
        let photo = try await Task.detached { try FeedPhoto.prepare(input) }.value
        let after = try metadata(photo.bytes)
        #expect(after[kCGImagePropertyGPSDictionary] == nil)
        #expect((after[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel] == nil)
        #expect(photo.bytes.count <= 60_000)
        let image = try #require(MediaImages.decode(photo.bytes, pixels: 192))
        #expect(image.width == 192 && image.height == 192)
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                                 bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: -12, y: -96, width: 192, height: 192))
        }
        #expect(pixel[0] > 200 && pixel[2] < 50)
        #expect(throws: FeedPhoto.Failure.self) { try FeedPhoto.prepare(Data()) }
    }

    @Test func boundaryKeepsBytesOnThePictureRecordAlone() async throws {
        let store = try InfluxStore.inMemory()
        let source = Source(id: "sample", kind: .rss, title: "Sample", colorIndex: 1)
        try await store.save(sources: [source])
        let choice = FeedChoices(picture: "asset:" + UUID().uuidString)
        let photo = try FeedPhoto.prepare(sample())
        try await store.editFeed(source, choices: choice, photo: photo.bytes)
        let batch = try #require(SyncBoundary.batch(from: store, limit: 20))
        let json = try #require(JSONSerialization.jsonObject(with: batch) as? [String: Any])
        let saves = try #require(json["save"] as? [[String: Any]])
        #expect(saves.allSatisfy { $0["asset"] == nil })
        let pictures = saves.filter { ($0["key"] as? String) == choice.picture }
        #expect(pictures.count == 1)
        #expect(pictures.first?["type"] as? String == "Setting")
        let string = try #require(pictures.first?["payload"] as? String)
        let payload = try #require(Data(base64Encoded: string))
        let fields = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect(fields["v"] as? Int == 2)
        let picture = try #require(fields["picture"] as? [String: Any])
        #expect(picture["bytes"] as? String == photo.bytes.base64EncodedString())
    }
}
