import Foundation
import Testing
@testable import InfluxKit

private func image(_ width: Int, _ height: Int) -> Item.Media {
    Item.Media(kind: .image, url: "https://example.com/\(width)x\(height).jpg", width: width, height: height)!
}

@Suite struct MediaGrids {
    @Test func noMediaHasNoBox() {
        #expect(MediaGrid.frames(for: [], width: 350).isEmpty)
        #expect(MediaGrid.height(for: [], width: 350) == 0)
    }

    @Test func oneImageKeepsItsShape() {
        let frames = MediaGrid.frames(for: [image(1600, 900)], width: 320)
        #expect(frames == [CGRect(x: 0, y: 0, width: 320, height: 180)])
    }

    @Test func anOrdinaryPortraitFillsTheWidthAndLosesALittle() {
        for (width, height) in [(960, 1200), (1500, 2000), (1000, 1500)] {
            #expect(MediaGrid.frames(for: [image(width, height)], width: 320) == [CGRect(x: 0, y: 0, width: 320, height: 400)])
        }
    }

    @Test func aTallImageIsNarrowedSoAllOfItShows() {
        for (width, height) in [(1000, 3000), (1170, 2532), (1080, 1920)] {
            for box in [320, 674, 1000] as [CGFloat] {
                let frame = MediaGrid.frames(for: [image(width, height)], width: box, enlarging: MediaGrid.mostEnlarged)[0]
                #expect(frame.minX == 0 && frame.width < box)
                #expect(frame.height == min(box * MediaGrid.tallest, MediaGrid.tallestWhole))
                // Its own shape, to the nearest point.
                #expect(abs(frame.width - frame.height * CGFloat(width) / CGFloat(height)) <= 0.5)
            }
        }
        // A long strip stays wide enough to make out, and is cut.
        #expect(MediaGrid.frames(for: [image(1000, 100_000)], width: 320) == [CGRect(x: 0, y: 0, width: 100, height: 400)])
        // So is a tall video's still.
        let video = Item.Media(kind: .video, url: "https://example.com/v.mp4", width: 1080, height: 1920)!
        #expect(MediaGrid.frames(for: [video], width: 320, enlarging: MediaGrid.enlarging(video)) == [CGRect(x: 0, y: 0, width: 225, height: 400)])
    }

    /// The reported picture's shape: about 100 by 300 pixels in a Mac
    /// column 674 points wide.
    @Test func aSmallTallImageIsNeitherBlownUpNorCut() {
        let small = image(106, 300)
        let enlarging = MediaGrid.enlarging(small)
        #expect(enlarging == MediaGrid.mostEnlarged)
        let frame = MediaGrid.frames(for: [small], width: 674, enlarging: enlarging, maxHeight: MediaGrid.tallestOnMac)[0]
        #expect(frame == CGRect(x: 0, y: 0, width: 159, height: 450))
        #expect(MediaGrid.drawn(small, in: frame, enlarging: enlarging) == frame)
        let phone = MediaGrid.frames(for: [small], width: 300, enlarging: enlarging)[0]
        #expect(phone.height == 375 && abs(phone.width - 132.5) <= 0.5)
    }

    @Test func aSmallImageIsNotBlownUp() {
        // An article's picture is a point a pixel at most.
        let square = image(151, 151)
        #expect(MediaGrid.frames(for: [square], width: 320, enlarging: MediaGrid.enlarging(square, inArticle: true))
                == [CGRect(x: 0, y: 0, width: 151, height: 151)])
        // A post's is half as large again.
        #expect(MediaGrid.frames(for: [image(300, 200)], width: 674, enlarging: MediaGrid.enlarging(image(300, 200)))
                == [CGRect(x: 0, y: 0, width: 450, height: 300)])
        // One that is nearly wide enough fills the box, as a large one does.
        for media in [image(500, 250), image(2000, 1000)] {
            #expect(MediaGrid.frames(for: [media], width: 674, enlarging: MediaGrid.enlarging(media))
                    == [CGRect(x: 0, y: 0, width: 674, height: 337)])
        }
        // So is a small GIF's still.
        let gif = Item.Media(kind: .gif, url: "https://example.com/g.mp4", width: 200, height: 150)!
        #expect(MediaGrid.frames(for: [gif], width: 674, enlarging: MediaGrid.enlarging(gif)) == [CGRect(x: 0, y: 0, width: 300, height: 225)])
        // A small video still fills the width: its still can be larger.
        let video = Item.Media(kind: .video, url: "https://example.com/v.mp4", width: 160, height: 90)!
        #expect(MediaGrid.height(for: [video], width: 320, enlarging: MediaGrid.enlarging(video, inArticle: true)) == 180)
    }

    @Test func aBareRatioIsNotTakenForASmallImage() {
        let ratio = image(16, 9)
        #expect(MediaGrid.enlarging(ratio) == .infinity)
        #expect(MediaGrid.frames(for: [ratio], width: 320, enlarging: MediaGrid.enlarging(ratio)) == [CGRect(x: 0, y: 0, width: 320, height: 180)])
        // It decodes at the size it is drawn, not at 16 pixels.
        #expect(MediaGrid.decodeSize(pixelWidth: 16, pixelHeight: 9, filling: CGSize(width: 320, height: 180), scale: 3) == 960)
        #expect(MediaGrid.largestDecode(pixelWidth: 16, pixelHeight: 9) > 2000)
        // A rich post states its files' own sizes, so a tiny one stays tiny.
        let tiny = Item.Media(kind: .image, url: "sammy-media:a@example.com/feed/tiny", width: 40, height: 30)!
        #expect(MediaGrid.frames(for: [tiny], width: 320, enlarging: MediaGrid.enlarging(tiny)) == [CGRect(x: 0, y: 0, width: 60, height: 45)])
    }

    @Test func aSmallPictureInATileIsDrawnWhole() {
        let tile = CGRect(x: 338, y: 0, width: 336, height: 379)
        let small = image(106, 300)
        let drawn = MediaGrid.drawn(small, in: tile, enlarging: MediaGrid.enlarging(small))
        #expect(tile.insetBy(dx: -0.01, dy: -0.01).contains(drawn))
        #expect(abs(drawn.midX - tile.midX) < 0.01 && abs(drawn.midY - tile.midY) < 0.01)
        #expect(abs(drawn.height - 379) < 0.01 && abs(drawn.width / drawn.height - 106.0 / 300) < 0.001)
        // A large one covers its tile, cut to fit.
        #expect(MediaGrid.drawn(image(1080, 1920), in: tile, enlarging: MediaGrid.mostEnlarged) == tile)
        #expect(MediaGrid.drawn(image(16, 9), in: tile, enlarging: .infinity) == tile)
    }

    @Test func anOpenPostsImageIsNoWiderThanItsPicture() {
        #expect(MediaGrid.widest(image(2000, 1000), maxHeight: 420, enlarging: 1.5) == 840)
        #expect(MediaGrid.widest(image(200, 100), maxHeight: 420, enlarging: 1.5) == 300)
        #expect(MediaGrid.widest(image(1000, 4000), maxHeight: 420, enlarging: 1.5) == 105)
        #expect(abs(MediaGrid.widest(image(16, 9), maxHeight: 90, enlarging: .infinity) - 160) < 0.01)
    }

    @Test func aHeightLimitKeepsTheWidth() {
        let limit = MediaGrid.tallestOnMac
        // A square and a landscape photo in a wide window, and grids.
        for media in [[image(1000, 1000)], [image(1600, 1200)], [image(1, 1), image(1, 1)], (0..<4).map { _ in image(1, 1) }] {
            let frames = MediaGrid.frames(for: media, width: 1000, maxHeight: limit)
            #expect(frames.map(\.maxX).max() == 1000)
            #expect(frames.map(\.maxY).max() == limit)
            #expect(MediaGrid.height(for: media, width: 1000, maxHeight: limit) == limit)
        }
        // One that is already short enough is left alone.
        #expect(MediaGrid.frames(for: [image(1600, 900)], width: 640, maxHeight: limit)
                == [CGRect(x: 0, y: 0, width: 640, height: 360)])
    }

    @Test func aPortraitIsNarrowedWhereTheHeightIsLimited() {
        let limit = MediaGrid.tallestOnMac
        #expect(MediaGrid.frames(for: [image(1500, 2000)], width: 674, maxHeight: limit) == [CGRect(x: 0, y: 0, width: 390, height: 520)])
        #expect(MediaGrid.frames(for: [image(960, 1200)], width: 1000, maxHeight: limit) == [CGRect(x: 0, y: 0, width: 416, height: 520)])
        // In a narrow window too, where only the width's own limit cuts.
        #expect(MediaGrid.frames(for: [image(1500, 2000)], width: 320, maxHeight: limit) == [CGRect(x: 0, y: 0, width: 300, height: 400)])
        // One that fits the limit fills the width.
        #expect(MediaGrid.frames(for: [image(960, 1200)], width: 320, maxHeight: limit) == [CGRect(x: 0, y: 0, width: 320, height: 400)])
    }

    @Test func aVeryWideImageStaysTallEnoughToSee() {
        #expect(MediaGrid.height(for: [image(100_000, 1)], width: 320) == MediaGrid.leastSide)
        // A banner keeps its shape.
        #expect(MediaGrid.height(for: [image(1500, 150)], width: 320) == 32)
    }

    @Test func gridsShareOneBoxAndNeverOverlap() {
        for count in 2...6 {
            let media = (0..<count).map { image(1000 + $0, 1000) }
            let frames = MediaGrid.frames(for: media, width: 351)
            #expect(frames.count == min(count, MediaGrid.maxTiles))
            #expect(MediaGrid.height(for: media, width: 351) == (351 / MediaGrid.gridAspect).rounded())
            for frame in frames {
                #expect(frame.minX >= 0 && frame.maxX <= 351 && frame.width > 0 && frame.height > 0)
            }
            for (i, a) in frames.enumerated() {
                for b in frames[(i + 1)...] { #expect(!a.intersects(b)) }
            }
            // The tiles reach both edges of the box.
            #expect(frames.map(\.maxX).max() == 351)
        }
    }

    @Test func twoTallPicturesShowWholeSideBySide() {
        let screenshot = image(1170, 2532), photo = image(1500, 2000)
        // On a phone they fill the width; a wide column stops at the height
        // a single tall picture stops at.
        for (width, maxHeight, height) in [(300, CGFloat.infinity, 322), (674, MediaGrid.tallestOnMac, 520)] as [(CGFloat, CGFloat, CGFloat)] {
            let frames = MediaGrid.frames(for: [screenshot, screenshot], width: width, enlarging: MediaGrid.mostEnlarged, maxHeight: maxHeight)
            #expect(frames.map(\.height) == [height, height])
            #expect(frames[1].minX == frames[0].maxX + MediaGrid.gap && frames[1].maxX <= width)
            for frame in frames { #expect(abs(frame.width - height * 1170 / 2532) <= 1) }
        }
        // Different shapes each keep their own.
        let mixed = MediaGrid.frames(for: [photo, screenshot], width: 300, enlarging: MediaGrid.mostEnlarged)
        #expect(mixed[0].height == mixed[1].height && mixed[1].maxX == 300)
        #expect(abs(mixed[0].width - mixed[0].height * 0.75) <= 1)
        #expect(abs(mixed[1].width - mixed[1].height * 1170 / 2532) <= 1)
        // One tall picture beside a wide one shares the usual box.
        #expect(MediaGrid.height(for: [screenshot, image(1600, 900)], width: 320) == 180)
        // Two strips stay wide enough to make out.
        let strips = MediaGrid.frames(for: [image(400, 6000), image(400, 6000)], width: 300, enlarging: MediaGrid.mostEnlarged)
        #expect(strips.map(\.size) == [CGSize(width: 94, height: 375), CGSize(width: 94, height: 375)])
    }

    @Test func twoSmallTallPicturesAreNotBlownUp() {
        let small = image(80, 160), smaller = image(65, 130)
        let frames = MediaGrid.frames(for: [small, smaller], width: 674, enlarging: MediaGrid.enlarging(small), maxHeight: MediaGrid.tallestOnMac)
        #expect(frames == [CGRect(x: 0, y: 0, width: 120, height: 240), CGRect(x: 122, y: 0, width: 120, height: 240)])
        #expect(MediaGrid.drawn(small, in: frames[0], enlarging: MediaGrid.mostEnlarged) == frames[0])
        // The smaller of the two shows whole within its frame.
        let drawn = MediaGrid.drawn(smaller, in: frames[1], enlarging: MediaGrid.mostEnlarged)
        #expect(abs(drawn.height - 195) < 0.01 && frames[1].contains(drawn))
        // Two bare ratios fill the width.
        #expect(MediaGrid.frames(for: [image(1, 2), image(1, 2)], width: 302).map(\.size)
                == [CGSize(width: 150, height: 300), CGSize(width: 150, height: 300)])
    }

    @Test func aSmallPictureBesideABareRatioOrVideoDoesNotShrinkThePair() {
        let small = image(80, 160)
        let ratio = image(1, 2)
        let video = Item.Media(kind: .video, url: "https://example.com/v.mp4", width: 100, height: 200)!
        let ratioFirst = MediaGrid.frames(for: [ratio, small], width: 674, enlarging: MediaGrid.enlarging(ratio), maxHeight: MediaGrid.tallestOnMac)
        let smallFirst = MediaGrid.frames(for: [small, ratio], width: 674, enlarging: MediaGrid.enlarging(small), maxHeight: MediaGrid.tallestOnMac)
        #expect(smallFirst.map(\.height) == ratioFirst.map(\.height))
        #expect(smallFirst[0].height == MediaGrid.tallestOnMac)

        let videoFirst = MediaGrid.frames(for: [video, small], width: 674, enlarging: MediaGrid.enlarging(video), maxHeight: MediaGrid.tallestOnMac)
        let smallBeforeVideo = MediaGrid.frames(for: [small, video], width: 674, enlarging: MediaGrid.enlarging(small), maxHeight: MediaGrid.tallestOnMac)
        #expect(smallBeforeVideo.map(\.height) == videoFirst.map(\.height))
        #expect(smallBeforeVideo[0].height == MediaGrid.tallestOnMac)
    }

    @Test func threeIsOneLeftAndTwoStackedRight() {
        let frames = MediaGrid.frames(for: [image(1, 1), image(1, 1), image(1, 1)], width: 320)
        #expect(frames[0].height == frames[1].height + frames[2].height + MediaGrid.gap)
        #expect(frames[1].minX == frames[2].minX && frames[1].maxY < frames[2].minY)
    }

    @Test func decodeSizeKeepsExtremeShapesWithinTheBudget() {
        // The reviewer's case: a 1000x100000 strip filling a 320-point-wide
        // tile at 3x would want a 96,000-pixel long side.
        let longest = MediaGrid.decodeSize(pixelWidth: 1000, pixelHeight: 100_000, filling: CGSize(width: 320, height: 400), scale: 3)
        let shortest = Double(longest) * 1000 / 100_000
        #expect(Double(longest) * shortest <= Double(MediaGrid.maxDecodedPixels))
        #expect(longest > 0)
        // The budget alone, for a file whose real shape differs from the
        // stored one.
        let side = MediaGrid.largestDecode(pixelWidth: 1000, pixelHeight: 100_000)
        #expect(Double(side) * Double(side) / 100 <= Double(MediaGrid.maxDecodedPixels))
        #expect(MediaGrid.largestDecode(pixelWidth: 1200, pixelHeight: 900) == 1200)
        // Ordinary photos are untouched by the budget.
        #expect(MediaGrid.decodeSize(pixelWidth: 4000, pixelHeight: 3000, filling: CGSize(width: 430, height: 323), scale: 3) == 1344)
    }
}
