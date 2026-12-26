import CoreGraphics
import Foundation
import ImageIO
import InfluxKit
import UniformTypeIdentifiers

/// Only these freshly drawn pixels enter the library. The picker file,
/// its name, EXIF, GPS data and camera metadata stay outside the store.
struct FeedPhoto: Sendable {
    let bytes: Data
    let preview: CGImage

    enum Failure: Error { case invalid }

    static func read(_ url: URL) throws -> FeedPhoto {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: inputLimit + 1) else { throw Failure.invalid }
        return try prepare(data)
    }

    private static let inputLimit = 64 * 1024 * 1024

    static func prepare(_ data: Data) throws -> FeedPhoto {
        guard data.count <= inputLimit, let image = MediaImages.decode(data, pixels: 1024),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw Failure.invalid }
        let side = 192
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw Failure.invalid }
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        let scale = CGFloat(side) / CGFloat(min(image.width, image.height))
        let width = CGFloat(image.width) * scale, height = CGFloat(image.height) * scale
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height))
        guard let preview = context.makeImage() else { throw Failure.invalid }
        for quality in [0.85, 0.70, 0.55] {
            let buffer = NSMutableData()
            guard let output = CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw Failure.invalid }
            CGImageDestinationAddImage(output, preview, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(output) else { throw Failure.invalid }
            if buffer.length <= InfluxStore.feedPictureByteLimit {
                return FeedPhoto(bytes: buffer as Data, preview: preview)
            }
        }
        throw Failure.invalid
    }
}
