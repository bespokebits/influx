import Testing
@testable import InfluxKit

/// The pictures the viewer moves through, and the one it opens on.
@Suite struct PostPicturesTests {
    private func media(_ kind: Item.Media.Kind, _ name: String) -> Item.Media {
        Item.Media(kind: kind, url: "https://cdn.example/\(name)", width: 1200, height: 900)!
    }

    @Test func opensOnThePictureThatWasPicked() throws {
        let four = ["a", "b", "c", "d"].map { media(.image, $0) }
        for index in four.indices {
            let pictures = try #require(PostPictures(in: four, openedAt: index))
            #expect(pictures.all == four)
            #expect(pictures.opened == index)
        }
    }

    /// A video between two pictures isn't one of them, so the picture after
    /// it is the second.
    @Test func leavesOutVideosAndGifs() throws {
        let mixed = [media(.image, "a"), media(.video, "v"), media(.image, "b"), media(.gif, "g")]
        let pictures = try #require(PostPictures(in: mixed, openedAt: 2))
        #expect(pictures.all.map(\.url) == ["https://cdn.example/a", "https://cdn.example/b"])
        #expect(pictures.opened == 1)
        #expect(PostPictures(in: mixed, openedAt: 1) == nil)
        #expect(PostPictures(in: mixed, openedAt: 3) == nil)
        #expect(PostPictures(in: mixed, openedAt: 4) == nil)
    }

    @Test func tellsTheSamePictureTwiceApart() throws {
        let twice = [media(.image, "a"), media(.image, "a")]
        #expect(PostPictures(in: twice, openedAt: 0)?.opened == 0)
        #expect(PostPictures(in: twice, openedAt: 1)?.opened == 1)
    }

    /// The sample timeline has posts with one, two and more pictures than
    /// the timeline has tiles.
    @Test func theSampleTimelineHasPostsWithSeveralPictures() {
        let counts = Set(SeedFeed.items(count: 400).map(\.media.count))
        #expect(counts.isSuperset(of: [0, 1, 2, 3, 4, 6]))
    }
}
