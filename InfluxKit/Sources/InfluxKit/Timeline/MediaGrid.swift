import Foundation

/// Where a row's images and videos sit, from their pixel sizes alone, so the
/// row's height is final before it is drawn.
public enum MediaGrid {
    /// Space between the tiles of a grid.
    public static let gap: CGFloat = 2
    /// The most tiles shown; later media is counted on the last tile.
    public static let maxTiles = 4
    /// A single image is never taller than this times the width of the box.
    public static let tallest: CGFloat = 1.25
    /// A single image up to this many times taller than wide fills the box's
    /// width and loses a little above and below, so ordinary portrait photos
    /// keep the column's edges. A taller one (a phone's screenshot, a strip
    /// cut from one) is narrowed instead, so all of it shows.
    public static let tallestFilling: CGFloat = 5.0 / 3.0
    /// The tallest a narrowed or small image is drawn, in points.
    public static let tallestWhole: CGFloat = 520
    /// An image's frame is never narrower than this times its height, so a
    /// long strip stays wide enough to make out; it is cut above and below.
    public static let narrowest: CGFloat = 0.25
    /// The least width and height of a single image's frame, in points.
    public static let leastSide: CGFloat = 24
    /// The most points a post's image is drawn across for each of its
    /// pixels. Past this it is plainly blurred, so it is drawn smaller than
    /// its box instead.
    public static let mostEnlarged: CGFloat = 1.5
    /// A size whose longest side is under this many pixels may be a bare
    /// ratio (Bluesky's can be 16 by 9), so it isn't taken for the file's own.
    public static let leastStatedSide = 128
    /// A link card's picture narrower than this many pixels is a thumbnail
    /// beside the words, never stretched across the card. X draws the same
    /// line for its large cards.
    public static let leastCardWidth = 300
    /// Two or more tiles share a 16:9 box.
    public static let gridAspect: CGFloat = 16.0 / 9.0
    /// The tallest picture, video or grid on the Mac, in points, whatever
    /// its width: a wide window would otherwise give one post more than a
    /// screen. A 16:9 picture meets it only where the text is over 920
    /// points wide. It would take 40 percent off a portrait photo, so there
    /// a portrait is narrowed to show whole (the maintainer, 2026-12-24).
    public static let tallestOnMac: CGFloat = 520

    /// The frame of each tile within a box `width` wide whose top is at zero,
    /// in the order of `media`, at most `maxTiles` of them.
    /// - One: the image's own shape, no taller than `tallest` times the
    ///   width. An ordinary one fills the width, cut to that height. One too
    ///   tall for that (`tallestFilling`, or any portrait that would be cut
    ///   where there is a `maxHeight`), or too small to fill the width at
    ///   `enlarging` points a pixel, keeps its shape at the left of the box,
    ///   whole. A tall video's or GIF's still is kept whole the same way.
    /// - Two: side by side. Two tall ones that the box would cut share a
    ///   height that shows both whole instead (the maintainer, 2026-12-24).
    /// - Three: one on the left, two stacked on the right.
    /// - Four or more: a two-by-two grid.
    ///
    /// The box is never taller than `maxHeight`; what no longer fits of an
    /// image that fills the width is cut off evenly above and below when it
    /// is drawn. `enlarging` is `enlarging(_:inArticle:)` for the first image; three
    /// or more don't use it.
    public static func frames(for media: [Item.Media], width: CGFloat, enlarging: CGFloat = .infinity,
                              maxHeight: CGFloat = .infinity) -> [CGRect] {
        guard width > 0 else { return [] }
        switch media.count {
        case 0:
            return []
        case 1:
            return [CGRect(origin: .zero, size: single(media[0], width: width, enlarging: enlarging, maxHeight: maxHeight))]
        default:
            let height = min((width / gridAspect).rounded(), maxHeight)
            let half = ((width - gap) / 2).rounded(.down)
            let right = width - half - gap
            let upper = ((height - gap) / 2).rounded(.down)
            let lower = height - upper - gap
            switch media.count {
            case 2:
                if let tall = tallPair(media, tile: half / height, width: width, enlarging: enlarging, maxHeight: maxHeight) { return tall }
                return [CGRect(x: 0, y: 0, width: half, height: height),
                        CGRect(x: half + gap, y: 0, width: right, height: height)]
            case 3:
                return [CGRect(x: 0, y: 0, width: half, height: height),
                        CGRect(x: half + gap, y: 0, width: right, height: upper),
                        CGRect(x: half + gap, y: upper + gap, width: right, height: lower)]
            default:
                return [CGRect(x: 0, y: 0, width: half, height: upper),
                        CGRect(x: half + gap, y: 0, width: right, height: upper),
                        CGRect(x: 0, y: upper + gap, width: half, height: lower),
                        CGRect(x: half + gap, y: upper + gap, width: right, height: lower)]
            }
        }
    }

    /// The size of a post's only image, or a video's still, in a box
    /// `width` wide.
    private static func single(_ media: Item.Media, width: CGFloat, enlarging: CGFloat, maxHeight: CGFloat) -> CGSize {
        let aspect = CGFloat(media.aspect)
        let limit = min((width * tallest).rounded(), maxHeight)
        let least = min(leastSide, width)
        let widest = min(width, max((CGFloat(media.width) * enlarging).rounded(), least))
        let cutPortrait = aspect < 1 && maxHeight < .infinity && (width / aspect).rounded() > limit
        if widest == width, aspect * tallestFilling >= 1, !cutPortrait {
            return CGSize(width: width, height: max(min((width / aspect).rounded(), limit), least))
        }
        let shape = max(aspect, narrowest)
        let height = min((widest / shape).rounded(), limit, tallestWhole)
        return CGSize(width: max(min((height * shape).rounded(), widest), least), height: max(height, least))
    }

    /// Two pictures that are both narrower for their height than `tile`,
    /// side by side at one height that shows each whole, from the left of a
    /// box `width` wide. Nil for any other two. They fill the width unless
    /// that would make them taller than a single image may be, or enlarge
    /// both past `enlarging`; the smaller of the two is then drawn whole in
    /// its frame (`drawn(_:in:enlarging:)`).
    private static func tallPair(_ media: [Item.Media], tile: CGFloat, width: CGFloat, enlarging: CGFloat, maxHeight: CGFloat) -> [CGRect]? {
        guard media.allSatisfy({ CGFloat($0.aspect) < tile }) else { return nil }
        let shapes = media.map { max(CGFloat($0.aspect), narrowest) }
        let both = shapes[0] + shapes[1]
        let filling = (width - gap) / both
        let inArticle = enlarging == 1
        let sharp = media.map { item -> CGFloat in
            let itemLimit = Self.enlarging(item, inArticle: inArticle)
            let cap = enlarging.isInfinite || itemLimit.isInfinite ? CGFloat.infinity : enlarging
            return CGFloat(item.height) * cap
        }.max() ?? .infinity
        let limit = max(min((width * tallest).rounded(), maxHeight, tallestWhole, sharp.rounded()), leastSide)
        let height = min(filling.rounded(), limit)
        let across = filling <= limit ? width - gap : min((height * both).rounded(), width - gap)
        let first = (across * shapes[0] / both).rounded()
        return [CGRect(x: 0, y: 0, width: first, height: height),
                CGRect(x: first + gap, y: 0, width: across - first, height: height)]
    }

    /// The most points to draw `media` across for each of its pixels: one
    /// for an article's picture, `mostEnlarged` for a post's. Infinite when
    /// its size may not be the file's own (`leastStatedSide`), and for a
    /// video, whose still can be larger than the video is stated to be. An article's size was read from its file, and a rich
    /// post's (`SammyMediaReference`) is stated to be it, however small.
    public static func enlarging(_ media: Item.Media, inArticle: Bool = false) -> CGFloat {
        guard media.kind != .video else { return .infinity }
        if inArticle { return 1 }
        guard max(media.width, media.height) >= leastStatedSide || media.url.hasPrefix(SammyMediaReference.scheme) else { return .infinity }
        return mostEnlarged
    }

    /// The widest a single image is drawn where the whole of it shows no
    /// taller than `maxHeight` (an open post).
    public static func widest(_ media: Item.Media, maxHeight: CGFloat, enlarging: CGFloat) -> CGFloat {
        max(min(maxHeight * CGFloat(media.aspect), CGFloat(media.width) * enlarging), leastSide)
    }

    /// The part of `frame` that `media` is drawn over: all of it, cut to
    /// fit, unless covering it would enlarge the image past `enlarging`
    /// points a pixel. Then the whole image, centred, as large as that and
    /// the frame allow: a small picture in a grid's tile.
    public static func drawn(_ media: Item.Media, in frame: CGRect, enlarging: CGFloat) -> CGRect {
        let width = CGFloat(media.width), height = CGFloat(media.height)
        let covering = max(frame.width / width, frame.height / height)
        // Frames are in whole points, which can put a covering one a little
        // past the limit.
        guard covering > enlarging * 1.1 else { return frame }
        let scale = min(enlarging, frame.width / width, frame.height / height)
        return CGRect(x: frame.midX - width * scale / 2, y: frame.midY - height * scale / 2,
                      width: width * scale, height: height * scale)
    }

    /// The height of the box `frames(for:width:enlarging:maxHeight:)` fills.
    public static func height(for media: [Item.Media], width: CGFloat, enlarging: CGFloat = .infinity,
                              maxHeight: CGFloat = .infinity) -> CGFloat {
        frames(for: media, width: width, enlarging: enlarging, maxHeight: maxHeight).map(\.maxY).max() ?? 0
    }

    /// The longest side, in pixels, to decode an image of `pixelWidth` by
    /// `pixelHeight` at so that it fills `frame` (in points, at `scale`)
    /// with no upscaling, rounded up to a multiple of 64 so nearby sizes
    /// share one decoded image. Never more than the image's own longest side
    /// (unless that may be a bare ratio, `leastStatedSide`),
    /// and never more than `maxPixels` decoded pixels, so an extreme shape
    /// (a 1000 by 100,000 strip filling a tile) can't ask for a huge bitmap;
    /// such an image is drawn softer instead.
    public static func decodeSize(pixelWidth: Int, pixelHeight: Int, filling frame: CGSize, scale: CGFloat,
                                  maxPixels: Int = maxDecodedPixels) -> Int {
        let longest = max(pixelWidth, pixelHeight)
        let cap = largestDecode(pixelWidth: pixelWidth, pixelHeight: pixelHeight, maxPixels: maxPixels)
        guard frame.width > 0, frame.height > 0, scale > 0 else { return cap }
        let fill = max(frame.width * scale / CGFloat(pixelWidth), frame.height * scale / CGFloat(pixelHeight))
        // Compared before it is converted: a stored image can state any
        // size, and a value past what an integer holds can't be converted.
        let wanted = (CGFloat(longest) * fill).rounded(.up)
        guard wanted < CGFloat(cap) else { return cap }
        let bucketed = (Int(wanted) + 63) / 64 * 64
        return min(max(bucketed, 64), cap)
    }

    /// The longest side an image of this shape may decode at: its own
    /// longest side, or less if that would exceed `maxPixels`. A side too
    /// short to be sure of (`leastStatedSide`) doesn't limit it: decoding
    /// never enlarges a file, so a small one still decodes at its own size.
    public static func largestDecode(pixelWidth: Int, pixelHeight: Int, maxPixels: Int = maxDecodedPixels) -> Int {
        let longest = max(pixelWidth, pixelHeight)
        let shortest = min(pixelWidth, pixelHeight)
        guard shortest > 0 else { return 1 }
        // The longest side at which the decoded area is `maxPixels`.
        let budget = Int((Double(maxPixels) * Double(longest) / Double(shortest)).squareRoot().rounded(.down))
        return max(1, longest < leastStatedSide ? budget : min(longest, budget))
    }

    /// About 16 MB as a 4-byte-per-pixel bitmap; a full-width tile on an
    /// iPhone 15 Pro Max at 3x needs about 2.4 million.
    public static let maxDecodedPixels = 4_194_304
}
