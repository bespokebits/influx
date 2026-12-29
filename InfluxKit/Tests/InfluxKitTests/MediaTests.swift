import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GRDB
import Testing
@testable import InfluxKit

@Suite struct ImageSizes {
    @Test func readsEachFormatsHeader() {
        #expect(ImageSize.parse(MediaFixtures.png(width: 1200, height: 630))! == (1200, 630))
        #expect(ImageSize.parse(MediaFixtures.gif(width: 320, height: 240))! == (320, 240))
        #expect(ImageSize.parse(MediaFixtures.jpeg(width: 1600, height: 900))! == (1600, 900))
        #expect(ImageSize.parse(MediaFixtures.webpLossy(width: 800, height: 450))! == (800, 450))
        #expect(ImageSize.parse(MediaFixtures.webpLossless(width: 640, height: 480))! == (640, 480))
        #expect(ImageSize.parse(MediaFixtures.webpExtended(width: 4000, height: 3000))! == (4000, 3000))
    }

    @Test func jpegsTurnedOnTheirSideSwapSides() {
        #expect(ImageSize.parse(MediaFixtures.jpeg(width: 4032, height: 3024, orientation: 6))! == (3024, 4032))
        #expect(ImageSize.parse(MediaFixtures.jpeg(width: 4032, height: 3024, orientation: 3))! == (4032, 3024))
    }

    @Test func otherBytesHaveNoSize() {
        #expect(ImageSize.parse(Data("<html>".utf8)) == nil)
        #expect(ImageSize.parse(MediaFixtures.png(width: 0, height: 10)) == nil)
        // A JPEG cut off before its frame header.
        #expect(ImageSize.parse(MediaFixtures.jpeg(width: 10, height: 10).prefix(20)) == nil)
    }
}

@Suite struct OpenGraphPages {
    private let page = URL(string: "https://www.site.example/post/1")!

    @Test func readsTitleSiteAndSizedImage() throws {
        let html = """
        <html><head>
        <meta property="og:title" content="Tom &amp; Jerry">
        <meta property="og:site_name" content="The Site">
        <meta property="og:url" content="/post/1?ref=og">
        <meta property="og:image" content="/img/1.jpg">
        <meta property="og:image:width" content="1200"><meta property="og:image:height" content="630">
        <meta property="og:image:alt" content="A cat">
        <title>Ignored</title></head><body><meta property="og:title" content="Body"></body></html>
        """
        let og = try #require(OpenGraph.parse(html, at: page))
        #expect(og.title == "Tom & Jerry")
        #expect(og.siteName == "The Site")
        #expect(og.url == "https://www.site.example/post/1?ref=og")
        #expect(og.imageURL == "https://www.site.example/img/1.jpg")
        #expect(og.imageWidth == 1200 && og.imageHeight == 630)
        #expect(og.imageAlt == "A cat")
    }

    @Test func fallsBackToTwitterTagsAndTitle() throws {
        let twitter = try #require(OpenGraph.parse(#"<head><meta name="twitter:title" content="Tw"><meta name="twitter:image" content="https://cdn.example/t.png"></head>"#, at: page))
        #expect(twitter.title == "Tw")
        #expect(twitter.imageURL == "https://cdn.example/t.png")
        let plain = try #require(OpenGraph.parse("<head><title> Just a <b>page</b> </title></head>", at: page))
        #expect(plain.title == "Just a page")
        #expect(plain.imageURL == nil)
        #expect(OpenGraph.parse("<head></head><body>no title</body>", at: page) == nil)
    }

    @Test func unusableImageURLsFallBackWithoutCarryingOverDimensions() throws {
        let fallbackToOG = """
        <head>
        <meta property="og:title" content="Card">
        <meta property="og:image:secure_url" content="data:image/png;base64,AA==">
        <meta property="og:image" content="HTTPS://cdn.example/og.jpg">
        <meta property="og:image:width" content="1200">
        <meta property="og:image:height" content="630">
        </head>
        """
        let og1 = try #require(OpenGraph.parse(fallbackToOG, at: page))
        #expect(og1.imageURL == "https://cdn.example/og.jpg")
        #expect(og1.imageWidth == 1200 && og1.imageHeight == 630)

        let fallbackToTwitter = """
        <head>
        <meta property="og:title" content="Card">
        <meta property="og:image" content="javascript:void(0)">
        <meta property="og:image:width" content="1200">
        <meta property="og:image:height" content="630">
        <meta property="og:image:alt" content="Old OG alt">
        <meta name="twitter:image" content="https://cdn.example/tw.jpg">
        <meta name="twitter:image:alt" content="Twitter alt">
        </head>
        """
        let og2 = try #require(OpenGraph.parse(fallbackToTwitter, at: page))
        #expect(og2.imageURL == "https://cdn.example/tw.jpg")
        // Dimensions from the unusable og:image must not be applied to twitter:image.
        #expect(og2.imageWidth == nil && og2.imageHeight == nil)
        #expect(og2.imageAlt == "Twitter alt")
    }

    /// A page may name several pictures under one key. The first the app can
    /// load is kept, with only what the page says of that one.
    @Test(arguments: [
        // Nothing is said of the second, so it takes nothing from the first.
        (#"<meta property="og:image" content="http://cdn.example/1.jpg">\#(first)<meta property="og:image" content="https://cdn.example/2.jpg">"#, nil, nil),
        // Each has its own.
        (#"<meta property="og:image" content="http://cdn.example/1.jpg">\#(first)<meta property="og:image" content="https://cdn.example/2.jpg">\#(second)"#, 800, "Second"),
        // An empty one is a picture too.
        (#"<meta property="og:image" content="">\#(first)<meta property="og:image" content="https://cdn.example/2.jpg">\#(second)"#, 800, "Second"),
        // The first is usable by its https address, and stays first.
        (#"<meta property="og:image" content="http://cdn.example/1.jpg"><meta property="og:image:secure_url" content="https://cdn.example/2.jpg">\#(second)<meta property="og:image" content="https://cdn.example/3.jpg">\#(first)"#, 800, "Second"),
        // The same picture named twice is one picture.
        (#"<meta property="og:image" content="https://cdn.example/2.jpg"><meta property="og:image" content="https://cdn.example/2.jpg">\#(second)"#, 800, "Second"),
        // The same rules for the other key.
        (#"<meta property="og:image" content="http://cdn.example/1.jpg">\#(first)<meta name="twitter:image" content="http://cdn.example/1.jpg"><meta name="twitter:image" content="https://cdn.example/2.jpg"><meta name="twitter:image:alt" content="Second">"#, nil, "Second"),
    ] as [(String, Int?, String?)])
    func theFirstUsablePictureOfSeveralIsKept(tags: String, width: Int?, alt: String?) throws {
        let og = try #require(OpenGraph.parse("<head><title>Card</title>\(tags)</head>", at: page))
        #expect(og.imageURL == "https://cdn.example/2.jpg")
        #expect(og.imageWidth == width && og.imageHeight == width.map { $0 * 3 / 4 })
        #expect(og.imageAlt == alt)
    }

    /// The app can't measure or draw an SVG, so the next picture is taken,
    /// and none at all when there is no other.
    @Test(arguments: [
        (#"<meta property="og:image" content="https://cdn.example/logo.svg"><meta property="og:image" content="https://cdn.example/2.jpg">\#(second)"#, "https://cdn.example/2.jpg", 800, "Second"),
        (#"<meta property="og:image" content="https://cdn.example/LOGO.SVG?v=2">\#(first)<meta name="twitter:image" content="https://cdn.example/2.jpg">"#, "https://cdn.example/2.jpg", nil, nil),
        (#"<meta property="og:image" content="https://cdn.example/logo"><meta property="og:image:type" content="image/svg+xml">\#(first)<meta property="og:image" content="https://cdn.example/2.jpg">"#, "https://cdn.example/2.jpg", nil, nil),
        (#"<meta property="og:image:secure_url" content="https://cdn.example/logo.svg"><meta property="og:image" content="https://cdn.example/2.jpg">\#(second)"#, "https://cdn.example/2.jpg", 800, "Second"),
        (#"<meta name="twitter:image" content="https://cdn.example/logo.svg"><meta name="twitter:image" content="https://cdn.example/2.jpg">"#, "https://cdn.example/2.jpg", nil, nil),
        (#"<meta property="og:image" content="https://cdn.example/logo.svg">\#(first)"#, nil, nil, nil),
        // Only the name of the file or its stated type says so.
        (#"<meta property="og:image" content="https://cdn.example/svg/2.jpg?from=logo.svg">\#(second)"#, "https://cdn.example/svg/2.jpg?from=logo.svg", 800, "Second"),
    ] as [(String, String?, Int?, String?)])
    func anSVGGivesWayToAPictureTheAppCanDraw(tags: String, url: String?, width: Int?, alt: String?) throws {
        let og = try #require(OpenGraph.parse("<head><title>Card</title>\(tags)</head>", at: page))
        #expect(og.imageURL == url)
        guard url != nil else { return }
        #expect(og.imageWidth == width)
        #expect(og.imageAlt == alt)
    }

    /// One Open Graph picture and one Twitter picture may be two pictures.
    /// Only the same address says they are one.
    @Test(arguments: [
        // Unusable, and another picture: nothing carries over.
        (#"<meta property="og:image" content="http://cdn.example/1.jpg">\#(first)<meta name="twitter:image" content="https://cdn.example/2.jpg">"#, nil, nil),
        (#"<meta property="og:image" content="">\#(first)<meta name="twitter:image" content="https://cdn.example/2.jpg">"#, nil, nil),
        // Usable without a description, beside another picture that has one.
        (#"<meta property="og:image" content="https://cdn.example/2.jpg"><meta name="twitter:image" content="https://cdn.example/1.jpg"><meta name="twitter:image:alt" content="First">"#, nil, nil),
        // The same address, over http in one: the same picture.
        (#"<meta property="og:image" content="http://cdn.example/2.jpg">\#(second)<meta name="twitter:image" content="https://cdn.example/2.jpg">"#, 800, "Second"),
        (#"<meta property="og:image" content="https://cdn.example/2.jpg"><meta name="twitter:image" content="http://cdn.example/2.jpg"><meta name="twitter:image:alt" content="Second">"#, nil, "Second"),
        // Each description beside its own picture wins.
        (#"<meta property="og:image" content="http://cdn.example/2.jpg">\#(first)<meta name="twitter:image" content="https://cdn.example/2.jpg"><meta name="twitter:image:alt" content="Second">"#, 1200, "Second"),
        // One picture in all, described under the other name.
        (#"<meta property="og:image" content="https://cdn.example/2.jpg"><meta name="twitter:image:alt" content="Second">"#, nil, "Second"),
    ] as [(String, Int?, String?)])
    func aDescriptionIsSharedOnlyByTheSamePicture(tags: String, width: Int?, alt: String?) throws {
        let og = try #require(OpenGraph.parse("<head><title>Card</title>\(tags)</head>", at: page))
        #expect(og.imageURL == "https://cdn.example/2.jpg")
        #expect(og.imageWidth == width)
        #expect(og.imageAlt == alt)
    }

    private static let first = #"<meta property="og:image:width" content="1200"><meta property="og:image:height" content="630"><meta property="og:image:alt" content="First">"#
    private static let second = #"<meta property="og:image:width" content="800"><meta property="og:image:height" content="600"><meta property="og:image:alt" content="Second">"#
}

@Suite struct Resolving {
    @Test func aLaterPostCanResolvePicturesAndCardsAfterAnOutage() async {
        let http = FakeHTTPClient { _ in throw ConnectorError.offline }
        let resolver = MediaResolver.testing(http)
        let media = [UnsizedMedia(kind: .image, url: "https://site.example/photo.png")]
        let card = "https://site.example/post"
        let thread = "https://site.example/thread"
        let site = "https://site.example/"
        #expect(await resolver.sized(media).isEmpty)
        #expect(await resolver.card(for: card) == nil)
        #expect(await resolver.cardWithoutPicture(for: thread) == nil)
        #expect(await resolver.siteIcon(for: site) == nil)

        http.respond { request in
            switch request.url?.path {
            case "/photo.png": .init(body: MediaFixtures.png(width: 800, height: 600))
            case "/": .init(text: #"<link rel="apple-touch-icon" href="/icon.png">"#)
            default: .init(text: "<title>Back online</title>")
            }
        }
        #expect(await resolver.sized(media).first?.width == 800)
        #expect(await resolver.card(for: card)?.title == "Back online")
        #expect(await resolver.cardWithoutPicture(for: thread)?.title == "Back online")
        #expect(await resolver.siteIcon(for: site) == "https://site.example/icon.png")
    }

    /// A server that is busy, or a body cut off as the line dropped, says
    /// nothing about the page, so the next post or refresh asks again.
    @Test(arguments: [408, 429, 500, 502, 503, 504, nil] as [Int?])
    func aPassingRefusalIsNotKept(status: Int?) async {
        let http = FakeHTTPClient { _ in
            guard let status else { throw HTTPResponseReader.Malformed() }
            return .init(status: status)
        }
        let resolver = MediaResolver.testing(http)
        let picture = "https://site.example/photo.png", post = "https://site.example/post", site = "https://site.example/"
        #expect(await resolver.imageSize(at: picture) == nil)
        #expect(await resolver.card(for: post) == nil)
        #expect(await resolver.siteIcon(for: site) == nil)

        http.respond { request in
            switch request.url?.path {
            case "/photo.png": .init(body: MediaFixtures.png(width: 800, height: 600))
            case "/": .init(text: #"<link rel="apple-touch-icon" href="/icon.png">"#)
            default: .init(text: "<title>Back</title>")
            }
        }
        #expect(await resolver.imageSize(at: picture)?.width == 800)
        #expect(await resolver.card(for: post)?.title == "Back")
        #expect(await resolver.siteIcon(for: site) == "https://site.example/icon.png")
    }

    @Test func aPageThatIsGoneIsStillAskedForOnce() async {
        for status in [401, 403, 404, 410] {
            let http = FakeHTTPClient { _ in .init(status: status) }
            let resolver = MediaResolver.testing(http)
            for _ in 0..<3 { #expect(await resolver.card(for: "https://site.example/post") == nil) }
            #expect(http.requests.count == 1)
        }
    }

    @Test func aSiteThatAnsweredWithoutAnIconIsStillReadOnce() async {
        let http = FakeHTTPClient { _ in .init(text: "<title>No icon declared</title>") }
        let resolver = MediaResolver.testing(http)
        for _ in 0..<3 { #expect(await resolver.siteIcon(for: "https://site.example/") == nil) }
        #expect(http.requests.count == 1)
    }

    @Test func aCardKeepsItsTitleButCanRecoverItsPictureAfterAnOutage() async {
        let html = #"<title>Page</title><meta property="og:image" content="/photo.png">"#
        let http = FakeHTTPClient { request in
            guard request.url?.path != "/photo.png" else { throw ConnectorError.offline }
            return .init(text: html)
        }
        let resolver = MediaResolver.testing(http)
        let page = "https://site.example/post"
        let first = await resolver.card(for: page)
        #expect(first?.title == "Page")
        #expect(first?.image == nil)
        http.respond { request in
            request.url?.path == "/photo.png" ? .init(body: MediaFixtures.png(width: 800, height: 600)) : .init(text: html)
        }
        #expect(await resolver.card(for: page)?.image?.width == 800)
        #expect(await resolver.card(for: page)?.image?.height == 600)
        #expect(http.requests.filter { $0.url?.path == "/photo.png" }.count == 2)
    }

    /// The app loads no picture over http, so a page whose first picture is
    /// one still gets its card's picture when it names another over https.
    @Test func aPictureOverHTTPGivesWayToOneTheAppCanLoad() async {
        let size = #"<meta property="og:image:width" content="1200"><meta property="og:image:height" content="630">"#
        let plain = #"<head><title>Page</title><meta property="og:image" content="http://cdn.example/og.png">"# + size
        let http = FakeHTTPClient(routes: [
            "https://site.example/both": .init(text: plain + #"<meta name="twitter:image" content="https://cdn.example/tw.png"></head>"#),
            "https://site.example/only": .init(text: plain + "</head>"),
            "https://site.example/drawing": .init(text: #"<head><title>Page</title><meta property="og:image" content="https://cdn.example/logo.svg"><meta property="og:image" content="https://cdn.example/tw.png"></head>"#),
            "https://site.example/two": .init(text: plain + #"<meta property="og:image" content="https://cdn.example/tw.png"></head>"#),
            "https://cdn.example/tw.png": .init(body: MediaFixtures.png(width: 800, height: 600)),
        ])
        let resolver = MediaResolver.testing(http)
        #expect(await resolver.card(for: "https://site.example/two")?.image
            == Item.Media(kind: .image, url: "https://cdn.example/tw.png", width: 800, height: 600))
        #expect(await resolver.card(for: "https://site.example/both")?.image
            == Item.Media(kind: .image, url: "https://cdn.example/tw.png", width: 800, height: 600))
        // An SVG is passed over without being asked for.
        #expect(await resolver.card(for: "https://site.example/drawing")?.image?.url == "https://cdn.example/tw.png")
        #expect(!http.requests.contains { $0.url?.path == "/logo.svg" })
        // On its own it would leave a box that never fills.
        let only = await resolver.card(for: "https://site.example/only")
        #expect(only?.title == "Page")
        #expect(only?.image == nil)
    }

    /// The pinned connection takes only a lower-case scheme, so nothing may
    /// reach it with another: not a page, a redirect or a picture.
    @Test func aSchemeInCapitalsIsSentInLowerCase() async {
        let http = FakeHTTPClient { request in
            guard let url = request.url, url.scheme == "https" else { return .init(status: 400) }
            return switch url.path {
            case "/moved": .init(status: 302, headers: ["Location": "HTTPS://site.example/page"], body: Data())
            case "/page": .init(text: #"<head><title>Page</title><meta property="og:image" content="HTTPS://cdn.example/og.png"><link rel="apple-touch-icon" href="HTTPS://site.example/icon.png"></head>"#)
            default: .init(body: MediaFixtures.png(width: 800, height: 600))
            }
        }
        let resolver = MediaResolver.testing(http)
        let card = await resolver.card(for: "HTTPS://site.example/moved")
        #expect(card?.image == Item.Media(kind: .image, url: "https://cdn.example/og.png", width: 800, height: 600))
        #expect(await resolver.siteIcon(for: "https://site.example/page") == "https://site.example/icon.png")
        #expect(await resolver.fetch("HTTPS://cdn.example/og.png", upTo: 100, timeout: .seconds(5)) != nil)
        #expect(http.requests.allSatisfy { $0.url?.scheme == "https" })
    }

    /// A redirect written in capitals is followed, and the busy server it
    /// leads to is asked again by the next post.
    @Test func aBusyServerBehindARedirectInCapitalsIsAskedAgain() async {
        let http = FakeHTTPClient { request in
            guard request.url?.scheme == "https" else { return .init(status: 400) }
            return request.url?.path == "/moved"
                ? .init(status: 302, headers: ["Location": "HTTPS://site.example/page"], body: Data())
                : .init(status: 503)
        }
        let resolver = MediaResolver.testing(http)
        #expect(await resolver.card(for: "https://site.example/moved") == nil)
        #expect(http.requests.map { $0.url?.absoluteString } == ["https://site.example/moved", "https://site.example/page"])

        http.respond { request in
            guard request.url?.scheme == "https" else { return .init(status: 400) }
            return request.url?.path == "/moved"
                ? .init(status: 302, headers: ["Location": "HTTPS://site.example/page"], body: Data())
                : .init(text: "<title>Back</title>")
        }
        #expect(await resolver.card(for: "https://site.example/moved")?.title == "Back")
    }

    @Test func cardsGetSizedImagesAndAreCached() async throws {
        let http = FakeHTTPClient(routes: [
            "https://www.site.example/a": .init(text: #"<head><meta property="og:title" content="A"><meta property="og:image" content="https://cdn.example/a.webp"></head>"#),
            "https://cdn.example/a.webp": .init(body: MediaFixtures.webpExtended(width: 1200, height: 800)),
        ])
        let resolver = MediaResolver.testing(http)
        let card = await resolver.card(for: "https://www.site.example/a")
        #expect(card == Item.LinkCard(url: "https://www.site.example/a", site: "site.example", title: "A",
                                      image: Item.Media(kind: .image, url: "https://cdn.example/a.webp", width: 1200, height: 800)))
        #expect(http.requests.last?.value(forHTTPHeaderField: "Range") == "bytes=0-16383")
        _ = await resolver.card(for: "https://www.site.example/a")
        #expect(http.requests.count == 2)
    }

    /// 16 KB is enough for almost every image; a JPEG whose size comes later
    /// is asked for once more, turned on its side or not.
    @Test func onlyAJPEGThatSaysItsSizeLateIsReadFurther() async {
        func size(_ body: Data) async -> (MediaResolver.Size?, [String?]) {
            let http = FakeHTTPClient(routes: ["https://cdn.example/i": .init(body: body)])
            let size = await MediaResolver.testing(http).imageSize(at: "https://cdn.example/i")
            return (size, http.requests.map { $0.value(forHTTPHeaderField: "Range") })
        }
        let long = Data(count: 40_000)
        for (body, expected) in [(MediaFixtures.png(width: 900, height: 600) + long, MediaResolver.Size(width: 900, height: 600)),
                                 (MediaFixtures.webpExtended(width: 900, height: 600) + long, .init(width: 900, height: 600)),
                                 (MediaFixtures.jpeg(width: 900, height: 600) + long, .init(width: 900, height: 600)),
                                 (Data("<svg>".utf8) + long, nil), (MediaFixtures.jpeg(width: 9, height: 9).prefix(20), nil)] {
            let (found, ranges) = await size(body)
            #expect(found == expected)
            #expect(ranges == ["bytes=0-16383"])
        }
        // A 30 KB segment, such as a colour profile, before the size.
        let segment = Data([0xFF, 0xE2, 0x75, 0x30]) + Data(count: 0x7530 - 2)
        for (orientation, expected) in [(nil, MediaResolver.Size(width: 900, height: 600)), (6, .init(width: 600, height: 900))] as [(UInt16?, MediaResolver.Size)] {
            var body = MediaFixtures.jpeg(width: 900, height: 600, orientation: orientation)
            // Just before the frame header, its last 19 bytes.
            body.insert(contentsOf: segment, at: body.count - 19)
            let (found, ranges) = await size(body)
            #expect(found == expected)
            #expect(ranges == ["bytes=0-16383", "bytes=0-65535"])
        }
    }

    @Test func aCardWhoseImageCantBeSizedKeepsItsTitle() async {
        let http = FakeHTTPClient(routes: [
            "https://site.example/b": .init(text: #"<head><meta property="og:title" content="B"><meta property="og:image" content="https://cdn.example/b.heic"></head>"#),
            "https://cdn.example/b.heic": .init(text: "not an image we read"),
        ])
        let card = await MediaResolver.testing(http).card(for: "https://site.example/b")
        #expect(card?.title == "B")
        #expect(card?.image == nil)
    }

    @Test func failuresGiveNothing() async {
        let http = FakeHTTPClient(routes: [:])
        let resolver = MediaResolver.testing(http)
        #expect(await resolver.card(for: "https://gone.example/") == nil)
        #expect(await resolver.card(for: "mailto:a@b.example") == nil)
        let media = await resolver.sized([UnsizedMedia(kind: .image, url: "https://gone.example/x.jpg")])
        #expect(media.isEmpty)
    }
}

@Suite struct ArticleImages {
    private let source = Source(id: "rss:https://site.example/feed", kind: .rss, title: "Site", url: "https://site.example/feed", colorIndex: 0)

    private func items(_ xml: String, routes: [String: FakeHTTPClient.Response] = [:]) async throws -> [Item] {
        let feed = try FeedParser.parse(Data(xml.utf8), baseURL: URL(string: source.url!))
        let response = HTTPURLResponse(url: URL(string: source.url!)!, statusCode: 200, httpVersion: nil, headerFields: [:])!
        let http = FakeHTTPClient(routes: routes)
        return await RSSConnector(client: http, resolver: .testing(http)).page(feed, response: response, from: source, fetchedAt: Date(timeIntervalSince1970: 0)).items
    }

    @Test func inlineImagesAreSizedAndTinyOnesSkipped() async throws {
        let xml = """
        <rss><channel><item><title>B</title><description><![CDATA[<p><img src="https://px.example/1x1.gif" width="1" height="1"> <img src="/big.png"> text</p>]]></description></item></channel></rss>
        """
        let items = try await items(xml, routes: ["https://site.example/big.png": .init(body: MediaFixtures.png(width: 900, height: 600))])
        #expect(items[0].media.map(\.url) == ["https://site.example/big.png"])
        #expect(items[0].media.first?.aspect == 1.5)
    }

    @Test func atomEnclosuresCount() async throws {
        let xml = """
        <feed xmlns="http://www.w3.org/2005/Atom"><title>F</title><entry><id>tag:x,1</id><title>C</title>
        <link rel="enclosure" type="image/gif" href="https://site.example/c.gif"/></entry></feed>
        """
        let items = try await items(xml, routes: ["https://site.example/c.gif": .init(body: MediaFixtures.gif(width: 400, height: 300))])
        #expect(items[0].media.first?.width == 400)
    }

    @Test func mediaRSSVideosComeWithTheirStill() async throws {
        let xml = """
        <rss xmlns:media="http://search.yahoo.com/mrss/"><channel><item><title>V</title>
        <media:content url="https://site.example/c.jpg" medium="image" width="1200" height="675"/>
        <enclosure url="https://site.example/e.mp4" type="video/mp4"/>
        <media:content url="https://site.example/s.m3u8" type="application/x-mpegURL" width="640" height="360"/>
        <media:group><media:content url="/v.mp4" type=" Video/MP4 " width="1920" height="1080">
        <media:thumbnail url="/v.jpg"/></media:content></media:group>
        </item></channel></rss>
        """
        let items = try await items(xml)
        #expect(items[0].media == [Item.Media(kind: .video, url: "https://site.example/v.mp4", previewURL: "https://site.example/v.jpg", width: 1920, height: 1080)!])
    }

    @Test func unsizedVideosAreSizedFromAStillOrMadeWide() async throws {
        let withStill = """
        <rss xmlns:media="http://search.yahoo.com/mrss/"><channel><item><title>W</title>
        <enclosure url="https://site.example/w.mov" type=" video/quicktime; codecs=&quot;avc1.42E01E&quot;"/><media:thumbnail url="https://site.example/w.jpg"/>
        </item></channel></rss>
        """
        let sized = try await items(withStill, routes: ["https://site.example/w.jpg": .init(body: MediaFixtures.jpeg(width: 1080, height: 1920))])
        #expect(sized[0].media == [Item.Media(kind: .video, url: "https://site.example/w.mov", previewURL: "https://site.example/w.jpg", width: 1080, height: 1920)!])

        let bare = """
        <feed xmlns="http://www.w3.org/2005/Atom"><title>F</title><entry><id>tag:x,2</id><title>X</title>
        <link rel="enclosure" type="video/mp4" href="https://site.example/x.mp4"/></entry></feed>
        """
        let wide = try await items(bare)
        #expect(wide[0].media == [Item.Media(kind: .video, url: "https://site.example/x.mp4", width: 1280, height: 720)!])
    }

    @Test func videosAppleCantPlayAreLeftOut() async throws {
        let xml = """
        <rss xmlns:media="http://search.yahoo.com/mrss/"><channel><item><title>Y</title>
        <enclosure url="https://site.example/y.mp3" type="audio/mpeg"/>
        <enclosure url="https://site.example/y.webm" type="video/webm"/>
        <enclosure url="https://site.example/y.m3u8"/>
        <media:content url="https://site.example/y.swf" medium="video" type="application/x-shockwave-flash"/>
        <media:content url="https://site.example/y.png" medium="image" width="800" height="600"/>
        </item></channel></rss>
        """
        let items = try await items(xml)
        #expect(items[0].media.map(\.kind) == [.image])
    }

    @Test func unusableMediaDoesNotHideAnArticlesPictureOrVideo() async throws {
        let xml = """
        <rss xmlns:media="http://search.yahoo.com/mrss/"><channel>
        <item><title>Picture</title>
        <media:content medium="image" url="http://site.example/old.jpg" width="900" height="600"/>
        <media:content medium="image" url="/logo.svg" width="900" height="600"/>
        <description><![CDATA[<img src="/lead.jpg" width="800" height="500">]]></description>
        </item>
        <item><title>Movie</title>
        <media:content medium="video" url="http://site.example/old.mp4" width="900" height="600"/>
        <media:content medium="video" url="/movie.mp4" width="800" height="500">
        <media:thumbnail url="http://site.example/old.jpg"/></media:content>
        <media:thumbnail url="/still.jpg"/>
        </item></channel></rss>
        """
        let articles = try await items(xml)
        #expect(articles[0].media == [Item.Media(kind: .image, url: "https://site.example/lead.jpg", width: 800, height: 500)!])
        #expect(articles[1].media == [Item.Media(kind: .video, url: "https://site.example/movie.mp4",
                                                 previewURL: "https://site.example/still.jpg", width: 800, height: 500)!])
    }

    @Test func statedTinyIconsDoNotStarveLeadImageAndInlineAltTextIsKept() async throws {
        let xml = """
        <rss><channel><item><title>Lead</title>
        <description><![CDATA[
            <img src="https://px.example/1.gif" width="1" height="1">
            <img src="https://px.example/2.gif" width="16" height="16">
            <img src="https://px.example/3.gif" width="32" height="32">
            <img src="/hero.png" alt="Red fox &amp; snow">
        ]]></description>
        </item></channel></rss>
        """
        let articles = try await items(xml, routes: [
            "https://site.example/hero.png": .init(body: MediaFixtures.png(width: 1200, height: 800)),
        ])
        #expect(articles[0].media == [Item.Media(kind: .image, url: "https://site.example/hero.png", width: 1200, height: 800, altText: "Red fox & snow")!])
    }

    /// A feed may name a picture with its size outside the text and with its
    /// description in it. The description is kept, and no other picture's.
    @Test func aPictureNamedTwiceKeepsTheDescriptionInTheText() async throws {
        let text = #"<![CDATA[<img src="/other.png" alt="Another"><img src="/lead.png" width="60" height="40" alt="Red fox &amp; snow">]]>"#
        let xml = """
        <rss xmlns:media="http://search.yahoo.com/mrss/"><channel>
        <item><title>Stated</title>
        <media:content medium="image" url="https://site.example/lead.png" width="900" height="600"/>
        <description>\(text)</description></item>
        <item><title>Largest of three</title>
        <media:content medium="image" url="https://site.example/one.png"/>
        <media:content medium="image" url="https://site.example/two.png"/>
        <media:content medium="image" url="https://site.example/lead.png"/>
        <description>\(text)</description></item>
        <item><title>Undescribed</title>
        <media:content medium="image" url="https://site.example/plain.png" width="900" height="600"/>
        <description>\(text)</description></item>
        </channel></rss>
        """
        let small = FakeHTTPClient.Response(body: MediaFixtures.png(width: 200, height: 150))
        let articles = try await items(xml, routes: [
            "https://site.example/one.png": small, "https://site.example/two.png": small,
            "https://site.example/lead.png": .init(body: MediaFixtures.png(width: 500, height: 400)),
            "https://site.example/other.png": .init(body: MediaFixtures.png(width: 1200, height: 800)),
        ])
        #expect(articles[0].media == [Item.Media(kind: .image, url: "https://site.example/lead.png", width: 900, height: 600, altText: "Red fox & snow")!])
        // The lead is the third and last tried, so the text's larger picture never is.
        #expect(articles[1].media == [Item.Media(kind: .image, url: "https://site.example/lead.png", width: 500, height: 400, altText: "Red fox & snow")!])
        #expect(articles[2].media == [Item.Media(kind: .image, url: "https://site.example/plain.png", width: 900, height: 600)!])
    }

    @Test func undeclaredMediaRSSIsReadAndBeatsASmallEnclosure() async throws {
        // As AV Club writes it: no xmlns:media, an untyped media:content, and
        // a 151-pixel enclosure of something else.
        let xml = """
        <rss version="2.0"><channel><title>S</title><item><title>Lead</title>
        <media:title>Not the title</media:title>
        <media:thumbnail>https://site.example/lead.jpg</media:thumbnail>
        <media:content url="https://site.example/lead.jpg"><media:credit>(Credit)</media:credit></media:content>
        <link>https://site.example/lead</link>
        <enclosure url="https://cdn.example/thumb.jpg" length="1024" type="image/jpeg"/>
        </item></channel></rss>
        """
        let items = try await items(xml, routes: [
            "https://site.example/lead.jpg": .init(body: MediaFixtures.jpeg(width: 1200, height: 675)),
            "https://cdn.example/thumb.jpg": .init(body: MediaFixtures.jpeg(width: 151, height: 151)),
        ])
        #expect(items[0].title == "Lead")
        #expect(items[0].media == [Item.Media(kind: .image, url: "https://site.example/lead.jpg", width: 1200, height: 675)!])
    }

    @Test func untypedMediaContentMustNameAPicture() throws {
        let xml = """
        <rss xmlns:media="http://search.yahoo.com/mrss/"><channel><item><title>P</title>
        <media:content url="https://site.example/episode.mp3"/>
        <media:content url="https://site.example/cover.png?w=1200"/>
        </item></channel></rss>
        """
        let feed = try FeedParser.parse(Data(xml.utf8))
        #expect(feed.entries[0].images.map(\.url) == ["https://site.example/cover.png?w=1200"])
    }

    @Test func aSmallFirstPictureGivesWayToALargerOne() async throws {
        let xml = """
        <rss><channel><item><title>T</title>
        <enclosure url="https://site.example/thumb.jpg" type="image/jpeg"/>
        <description><![CDATA[<img src="/mid.jpg"><img src="/full.jpg">]]></description>
        </item></channel></rss>
        """
        let routes: [String: FakeHTTPClient.Response] = [
            "https://site.example/thumb.jpg": .init(body: MediaFixtures.jpeg(width: 151, height: 151)),
            "https://site.example/mid.jpg": .init(body: MediaFixtures.jpeg(width: 400, height: 300)),
            "https://site.example/full.jpg": .init(body: MediaFixtures.jpeg(width: 1600, height: 900)),
        ]
        #expect(try await items(xml, routes: routes)[0].media.map(\.url) == ["https://site.example/full.jpg"])

        // With nothing good enough, the largest of those tried.
        var smaller = routes
        smaller["https://site.example/full.jpg"] = .init(body: MediaFixtures.jpeg(width: 300, height: 200))
        #expect(try await items(xml, routes: smaller)[0].media.map(\.url) == ["https://site.example/mid.jpg"])
    }

    @Test func absurdStatedSizesAreIgnoredForTheFilesOwn() async throws {
        // A valid small picture, then one whose stated height would crash
        // layout: the stated size is dropped and the file measured.
        let xml = """
        <rss xmlns:media="http://search.yahoo.com/mrss/"><channel><item><title>H</title>
        <media:content url="https://site.example/a.jpg" medium="image" width="300" height="200"/>
        <media:content url="https://site.example/b.jpg" medium="image" width="500" height="9223372036854775807"/>
        <media:content url="https://site.example/c.jpg" medium="image" width="400" height="-3"/>
        </item></channel></rss>
        """
        let items = try await items(xml, routes: ["https://site.example/b.jpg": .init(body: MediaFixtures.jpeg(width: 500, height: 400))])
        #expect(items[0].media == [Item.Media(kind: .image, url: "https://site.example/b.jpg", width: 500, height: 400)!])
        #expect(FeedParser.statedSide("100001") == nil && FeedParser.statedSide(" 640 ") == 640)
    }

    @Test func articlesWithoutImagesHaveNone() async throws {
        let items = try await items("<rss><channel><item><title>D</title><description>Plain</description></item></channel></rss>")
        #expect(items[0].media.isEmpty)
    }
}

@Suite struct StoringMedia {
    @Test func sizedMediaAndCardImagesRoundTrip() async throws {
        let store = try InfluxStore.inMemory()
        let source = Source(id: "s", kind: .mastodonHome, title: "S", colorIndex: 0)
        try await store.save(sources: [source])
        let image = Item.Media(kind: .image, url: "https://cdn.example/i.jpg", width: 3, height: 2)
        let card = Item.LinkCard(url: "https://site.example/", site: "site.example", title: "T", image: image)
        try await store.insert([Item(sourceID: "s", remoteID: "1", kind: .post, mergeKey: "k", authorName: "A", authorHandle: "@a",
                                     body: "b", publishedAt: Date(), fetchedAt: Date(), linkCard: card, media: [image!])])
        let row = try #require(try await store.rows().first)
        #expect(row.linkCard?.image?.aspect == 1.5)
        #expect(row.media.count == 1)
    }

    @Test func cardsStoredBeforeImagesDecode() throws {
        let old = try JSONDecoder().decode(Item.LinkCard.self, from: Data(#"{"url":"u","site":"s","title":"t"}"#.utf8))
        #expect(old.image == nil)
    }
}

@Suite struct MastodonSizes {
    @Test func onlySanePixelCountsCount() {
        #expect(MastodonMapper.pixels(1600, 1200)! == (1600, 1200))
        #expect(MastodonMapper.pixels(553.6, 415.5)! == (554, 416))
        #expect(MastodonMapper.pixels(nil, 10) == nil)
        #expect(MastodonMapper.pixels(0, 10) == nil)
        #expect(MastodonMapper.pixels(.nan, 10) == nil)
        #expect(MastodonMapper.pixels(.infinity, 10) == nil)
        #expect(MastodonMapper.pixels(1e300, 10) == nil)
    }
}

@Suite struct AuthorsPictures {
    private static let stored = "https://cdn.bsky.app/img/avatar/plain/did:plc:sam/bafkreisam"
    private static let small = "https://cdn.bsky.app/img/avatar_thumbnail/plain/did:plc:sam/bafkreisam"

    private static func load(_ http: FakeHTTPClient, _ url: String = stored, pixels: Int = 128) async -> Data? {
        await MediaResolver.testing(http).avatar(url, pixels: pixels, upTo: 1_000_000, timeout: .seconds(5))
    }

    @Test(arguments: [
        (stored, 128, small),
        (stored + "@jpeg", 64, small + "@jpeg"),
        // Larger text draws more than the small copy is sure to have.
        (stored, 192, nil),
        ("https://cdn.bsky.app/img/banner/plain/did:plc:sam/bafkreisam", 128, nil),
        (small, 128, nil),
        ("https://cdn.bsky.app/img/avatar/plain/", 128, nil),
        ("http://cdn.bsky.app/img/avatar/plain/did:plc:sam/bafkreisam", 128, nil),
        ("https://cdn.bsky.app.example/img/avatar/plain/did:plc:sam/bafkreisam", 128, nil),
        ("https://cdn.bsky.app:8443/img/avatar/plain/did:plc:sam/bafkreisam", 128, nil),
        ("https://example.social/img/avatar/plain/did:plc:sam/bafkreisam", 128, nil),
    ] as [(String, Int, String?)])
    func onlyABlueskyPictureDrawnSmallHasASmallerCopy(url: String, pixels: Int, expected: String?) {
        #expect(BlueskyPicture.small(url, pixels: pixels) == expected)
    }

    @Test func theSmallerCopyIsAllThatIsRead() async {
        let picture = MediaFixtures.webpLossy(width: 128, height: 128)
        let http = FakeHTTPClient(routes: [Self.small: .init(body: picture)])
        #expect(await Self.load(http) == picture)
        #expect(http.requests.map { $0.url?.absoluteString } == [Self.small])
    }

    @Test func withoutASmallerCopyTheStoredAddressIsRead() async {
        let picture = MediaFixtures.webpLossy(width: 1000, height: 1000)
        for missing in [FakeHTTPClient.Response(status: 404), .init(text: "<html>Not a picture</html>"), .init()] {
            let http = FakeHTTPClient(routes: [Self.small: missing, Self.stored: .init(body: picture)])
            #expect(await Self.load(http) == picture)
            #expect(http.requests.map { $0.url?.absoluteString } == [Self.small, Self.stored])
        }
    }

    @Test func aPictureFromElsewhereIsReadOnceWhateverItHolds() async {
        let url = "https://example.social/avatars/sam.png"
        let http = FakeHTTPClient(routes: [url: .init(text: "unreadable")])
        #expect(await Self.load(http, url) == Data("unreadable".utf8))
        #expect(http.requests.count == 1)
    }

    /// Its row scrolled away while the smaller copy was on its way.
    @Test func aCancelledLoadDoesNotGoOnToTheStoredAddress() async {
        let http = FakeHTTPClient(routes: [Self.stored: .init(body: MediaFixtures.png(width: 1000, height: 1000))])
        let load = Task { () -> Data? in
            withUnsafeCurrentTask { $0?.cancel() }
            return await Self.load(http)
        }
        #expect(await load.value == nil)
        #expect(!http.requests.contains { $0.url?.absoluteString == Self.stored })
    }
}

@Suite struct ReadingLimits {
    @Test func lookupsReadOnlyTheStartOfABody() async {
        let huge = MediaFixtures.png(width: 640, height: 480) + Data(count: 1_000_000)
        let http = FakeHTTPClient(routes: ["https://cdn.example/big.png": .init(body: huge)])
        let (data, _) = try! await http.send(URLRequest(url: URL(string: "https://cdn.example/big.png")!), upTo: 100, at: [93, 184, 216, 34])
        #expect(data.count == 100)
        let media = await MediaResolver.testing(http).sized([UnsizedMedia(kind: .image, url: "https://cdn.example/big.png")])
        #expect(media.first?.width == 640)
    }
}

@Suite struct PrivateDestinations {
    @Test func onlyPublicNamesQualify() {
        for host in ["www.site.example", "cdn.example.com.", "xn--bcher-kva.example"] {
            #expect(PublicAddress.isPublicName(host), "\(host)")
        }
        for host in ["localhost", "printer.local", "nas", "db.internal", "router.home.arpa", "127.0.0.1", "2130706433", "0x7f.1",
                     "::1", "10.0.0.1.", "a..example", "app.localhost"] {
            #expect(!PublicAddress.isPublicName(host), "\(host)")
        }
    }

    @Test func onlyPublicAddressesQualify() {
        #expect(PublicAddress.isPublic([93, 184, 216, 34]))
        #expect(PublicAddress.isPublic([0x26, 0x06, 0x47, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x68, 0x10, 0x84, 0x28]))
        for v4: [UInt8] in [[127, 0, 0, 1], [10, 1, 2, 3], [172, 20, 0, 1], [192, 168, 1, 1], [169, 254, 169, 254], [100, 100, 0, 1], [0, 0, 0, 0], [224, 0, 0, 1]] {
            #expect(!PublicAddress.isPublic(v4), "\(v4)")
        }
        let loopback6: [UInt8] = Array(repeating: 0, count: 15) + [1]
        let mapped: [UInt8] = Array(repeating: 0, count: 10) + [0xFF, 0xFF, 192, 168, 0, 1]
        let uniqueLocal: [UInt8] = [0xFD] + Array(repeating: 0, count: 15)
        let linkLocal: [UInt8] = [0xFE, 0x80] + Array(repeating: 0, count: 14)
        for v6 in [loopback6, mapped, uniqueLocal, linkLocal] {
            #expect(!PublicAddress.isPublic(v6), "\(v6)")
        }
    }

    /// IPv6 has many ways to write an address that isn't on the public
    /// internet, or that stands for an IPv4 one. Only global unicast is
    /// public, less the ranges set aside within it.
    @Test func onlyGlobalUnicastIPv6IsPublic() throws {
        let notPublic = [
            // Local-use translation may place IPv4 before the last 32 bits.
            "64:ff9b:1:abcd:a:0:100:0", "64:ff9b:1::5db8:d822", "64:ff9b:1:ffff:ffff:ffff:101:101",
            "::192.168.1.1", "::127.0.0.1", "::169.254.169.254", "::93.184.216.34", // IPv4-compatible
            "64:ff9b:1::c0a8:101", "64:ff9b:1::7f00:1", "64:ff9b::7f00:1",          // NAT64 of a private address
            "2002:c0a8:101::1", "2002:5db8:d822::1",                                // 6to4
            "2001:0:4136:e378:8000:63bf:3fff:fdd2", "2001:1::1", "2001:1ff::1",     // Teredo and the rest of 2001::/23
            "2001:db8::1", "3fff::1", "3fff:fff::1",                                // documentation
            "100::1", "::", "::1", "fe80::1", "fec0::1", "ff02::1", "4000::1", "e000::1",
        ]
        for text in notPublic {
            let bytes = try #require(PublicAddress.parse(text), "\(text)")
            #expect(!PublicAddress.isPublic(bytes), "\(text)")
        }
        let global = [
            "2606:4700::6810:8428", "2a00:1450:4001::200e", "2001:200::1", "2001:4860:4860::8888", "2003::1", "3ffe::1", "3fff:1000::1",
            "64:ff9b::5db8:d822", "::ffff:93.184.216.34",
        ]
        for text in global {
            let bytes = try #require(PublicAddress.parse(text), "\(text)")
            #expect(PublicAddress.isPublic(bytes), "\(text)")
        }
    }

    @Test func theSystemResolverAnswers() {
        let local = PublicAddress.addresses(of: "localhost")
        #expect(local?.isEmpty == false)
        #expect(local?.allSatisfy { !PublicAddress.isPublic($0) } == true)
    }

    @Test func privateDestinationsAreNeverRequested() async {
        let http = FakeHTTPClient { _ in .init(text: "<title>Secret</title>") }
        let resolver = MediaResolver.testing(http, addresses: ["rebound.example": [[192, 168, 1, 10]]])
        for url in ["http://127.0.0.1/", "http://localhost:8080/", "http://[::1]/", "https://rebound.example/", "http://router.local/"] {
            #expect(await resolver.card(for: url) == nil, "\(url)")
        }
        #expect(http.requests.isEmpty)
    }

    @Test func requestsGoToTheAddressThatWasChecked() async {
        let http = FakeHTTPClient { _ in .init(text: "<title>Pinned</title>") }
        let resolver = MediaResolver.testing(http, addresses: ["dual.example": [[0x26, 0x06, 0x47, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x68, 0x10, 0x84, 0x28], [104, 16, 132, 40]]])
        #expect(await resolver.card(for: "https://dual.example/")?.title == "Pinned")
        #expect(http.addresses == [[104, 16, 132, 40]])
    }

    @Test func plainHTTPIsNotLookedUp() async {
        let http = FakeHTTPClient { _ in .init(text: "<title>Cleartext</title>") }
        #expect(await MediaResolver.testing(http).card(for: "http://site.example/") == nil)
        #expect(http.requests.isEmpty)
    }

    @Test func addressesParse() {
        #expect(PublicAddress.parse("93.184.216.34") == [93, 184, 216, 34])
        #expect(PublicAddress.parse("[::1]") == Array(repeating: 0, count: 15) + [1])
        #expect(PublicAddress.parse("fe80::1%en0")?.prefix(2) == [0xFE, 0x80])
        #expect(PublicAddress.parse("not an address") == nil)
    }

    @Test func urlSessionRefusesPinnedRequestsWithoutNetworkFramework() async {
        #if !canImport(Network)
        await #expect(throws: ConnectorError.self) {
            _ = try await URLSession.shared.send(URLRequest(url: URL(string: "https://site.example/")!), upTo: 10, at: [93, 184, 216, 34])
        }
        #endif
    }

    @Test func redirectsAreCheckedAtEveryHop() async {
        let http = FakeHTTPClient(routes: [
            "https://short.example/a": .init(status: 301, headers: ["Location": "https://site.example/a"], body: Data()),
            "https://site.example/a": .init(text: "<title>Followed</title>"),
            "https://short.example/b": .init(status: 302, headers: ["Location": "http://192.168.1.1/admin"], body: Data()),
        ])
        let resolver = MediaResolver.testing(http)
        let followed = await resolver.card(for: "https://short.example/a")
        #expect(followed?.title == "Followed")
        #expect(followed?.url == "https://site.example/a")
        #expect(await resolver.card(for: "https://short.example/b") == nil)
        #expect(http.requests.map(\.url?.absoluteString) == ["https://short.example/a", "https://site.example/a", "https://short.example/b"])
    }
}

@Suite struct LookupDeadlines {
    /// Answers after a long wait, as a server dripping bytes would.
    private struct SlowClient: HTTPClient {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await Task.sleep(for: .seconds(30))
            return (Data("<title>Late</title>".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!)
        }

        func send(_ request: URLRequest, upTo limit: Int, at address: [UInt8]) async throws -> (Data, HTTPURLResponse) {
            try await send(request)
        }
        func send(_ request: URLRequest, followingRedirectsOnlyTo allowed: @escaping @Sendable (URL) -> Bool) async throws -> (Data, HTTPURLResponse) {
            try await send(request)
        }
    }

    @Test func aSlowLookupGivesUpOnTime() async {
        let resolver = MediaResolver.testing(SlowClient(), timeout: .milliseconds(200))
        let clock = ContinuousClock()
        let start = clock.now
        #expect(await resolver.card(for: "https://slow.example/") == nil)
        #expect(await resolver.imageSize(at: "https://slow.example/i.png") == nil)
        #expect(clock.now - start < .seconds(3))
    }

    @Test func aSlowResolverGivesUpOnTime() async {
        let never = AddressLookup { _ in
            try? await Task.sleep(for: .seconds(30))
            return nil
        }
        let resolver = MediaResolver(client: FakeHTTPClient(routes: [:]), addresses: never, timeout: .milliseconds(200))
        let clock = ContinuousClock()
        let start = clock.now
        #expect(await resolver.card(for: "https://slow.example/") == nil)
        #expect(clock.now - start < .seconds(3))
    }

    @Test func pageAndImageShareOneDeadline() async {
        struct SlowImages: HTTPClient {
            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                try await Task.sleep(for: .milliseconds(350))
                if request.url?.path == "/slow.png" {
                    return (MediaFixtures.png(width: 200, height: 100),
                            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!)
                }
                let page = #"<head><meta property="og:title" content="Kept"><meta property="og:image" content="https://site.example/slow.png"></head>"#
                return (Data(page.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!)
            }

            func send(_ request: URLRequest, upTo limit: Int, at address: [UInt8]) async throws -> (Data, HTTPURLResponse) {
                try await send(request)
            }
            func send(_ request: URLRequest, followingRedirectsOnlyTo allowed: @escaping @Sendable (URL) -> Bool) async throws -> (Data, HTTPURLResponse) {
                try await send(request)
            }
        }
        // Both responses fit individually, but together run past the deadline.
        let resolver = MediaResolver.testing(SlowImages(), timeout: .milliseconds(500))
        let card = await resolver.card(for: "https://site.example/post")
        #expect(card?.title == "Kept")
        #expect(card?.image == nil)
        #expect(await resolver.imageSize(at: "https://site.example/slow.png")?.width == 200)
    }

    @Test func fetchesFollowTheSameRules() async {
        let image = Data(repeating: 7, count: 1_000)
        let http = FakeHTTPClient(routes: [
            "https://cdn.example/photo.jpg": .init(body: image),
            "https://cdn.example/moved.jpg": .init(status: 302, headers: ["Location": "https://router.local/x.jpg"], body: Data()),
        ])
        let resolver = MediaResolver.testing(http)
        #expect(await resolver.fetch("https://cdn.example/photo.jpg", upTo: 100, timeout: .seconds(5)) == image.prefix(100))
        #expect(await resolver.fetch("https://cdn.example/moved.jpg", upTo: 100, timeout: .seconds(5)) == nil)
        #expect(await resolver.fetch("http://cdn.example/photo.jpg", upTo: 100, timeout: .seconds(5)) == nil)
        #expect(await MediaResolver.testing(SlowClient()).fetch("https://slow.example/i.jpg", upTo: 100, timeout: .milliseconds(200)) == nil)
    }

    @Test func everyLookupSaysWhoItIs() async {
        let http = FakeHTTPClient { request in
            switch request.url?.path {
            case "/page": .init(text: #"<head><meta property="og:title" content="T"><meta property="og:image" content="https://cdn.example/i.png"></head>"#)
            case "/i.png": .init(body: MediaFixtures.png(width: 200, height: 100))
            default: .init(status: 206, headers: ["Content-Range": "bytes 0-1/4"], body: Data([0, 1]))
            }
        }
        let resolver = MediaResolver.testing(http)
        _ = await resolver.card(for: "https://site.example/page")
        _ = await resolver.fetch("https://cdn.example/i.png", upTo: 100, timeout: .seconds(5))
        _ = await resolver.fetch("https://cdn.example/v.mp4", bytes: 0...1, upTo: 100, timeout: .seconds(5))
        _ = await resolver.sized([UnsizedMedia(kind: .image, url: "https://cdn.example/i.png?probe")])
        #expect(http.requests.count >= 5)
        #expect(http.requests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == RSSConnector.userAgent })
    }

    @Test func rangedFetchesSayWhatCameBack() async {
        let http = FakeHTTPClient { request in
            switch (request.url?.path, request.value(forHTTPHeaderField: "Range")) {
            case ("/v.mp4", "bytes=0-1"?):
                .init(status: 206, headers: ["Content-Type": "video/mp4", "Content-Range": "bytes 0-1/5000"], body: Data([0, 1]))
            case ("/v.mp4", nil):
                .init(status: 200, headers: ["Content-Type": "video/mp4", "Content-Length": "4"], body: Data([0, 1, 2, 3]))
            default:
                .init(status: 404)
            }
        }
        let resolver = MediaResolver.testing(http)
        let part = await resolver.fetch("https://cdn.example/v.mp4", bytes: 0...1, upTo: 100, timeout: .seconds(5))
        #expect(part == RangedResponse(data: Data([0, 1]), statusCode: 206, contentType: "video/mp4", totalLength: 5000))
        let whole = await resolver.fetch("https://cdn.example/v.mp4", bytes: nil, upTo: 100, timeout: .seconds(5))
        #expect(whole?.statusCode == 200 && whole?.totalLength == 4)
        #expect(await resolver.fetch("https://cdn.example/v.mp4", bytes: -1...1, upTo: 100, timeout: .seconds(5)) == nil)
        #expect(await resolver.fetch("http://cdn.example/v.mp4", bytes: 0...1, upTo: 100, timeout: .seconds(5)) == nil)
        #expect(RangedResponse.totalLength(status: 206, contentLength: "2", contentRange: "bytes 0-1/*") == nil)
    }

    @Test func postsSharingALinkShareOneLookup() async {
        let http = FakeHTTPClient(routes: ["https://site.example/shared": .init(text: "<title>Shared</title>")])
        let resolver = MediaResolver.testing(http)
        async let first = resolver.card(for: "https://site.example/shared")
        async let second = resolver.card(for: "https://site.example/shared")
        let titles = await [first?.title, second?.title]
        #expect(titles == ["Shared", "Shared"])
        #expect(http.requests.count == 1)
    }
}

/// Many pictures to size at once over one thin line, as on a first refresh
/// or after a night away.
@Suite struct PicturesOnAThinLine {
    /// A line that brings one lookup's bytes every `each` seconds, shared
    /// evenly by the lookups under way. The feed itself comes at once, and
    /// a host in `silent` never answers.
    private final class ThinLine: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var underWay = 0
        let feed: String
        let each = 0.02
        let silent: Set<String>

        init(feed: String, silent: Set<String>) {
            self.feed = feed
            self.silent = silent
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            (Data(feed.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!)
        }

        func send(_ request: URLRequest, followingRedirectsOnlyTo allowed: @escaping @Sendable (URL) -> Bool) async throws -> (Data, HTTPURLResponse) {
            try await send(request)
        }

        func sendNotingMove(_ request: URLRequest, upTo limit: Int, following allowed: @escaping @Sendable (_ from: URL, _ to: URL) async throws -> Bool) async throws -> (data: Data, response: HTTPURLResponse, movedTo: URL?) {
            let (data, response) = try await send(request)
            return (data, response, nil)
        }

        func send(_ request: URLRequest, upTo limit: Int, at address: [UInt8]) async throws -> (Data, HTTPURLResponse) {
            if silent.contains(request.url!.host()!) { try await Task.sleep(for: .seconds(60)) }
            lock.withLock { underWay += 1 }
            defer { lock.withLock { underWay -= 1 } }
            var left = 1.0
            var last = ContinuousClock.now
            while left > 0 {
                try await Task.sleep(for: .milliseconds(5))
                let now = ContinuousClock.now
                left -= (now - last).seconds / each / Double(lock.withLock { underWay })
                last = now
            }
            return (MediaFixtures.png(width: 800, height: 600),
                    HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil, headerFields: [:])!)
        }
    }

    private let source = Source(id: "rss:https://feed.example.com/rss", kind: .rss, title: "Example",
                                url: "https://feed.example.com/rss", colorIndex: 0)

    /// Whether each article of a feed fetched over the line has a picture,
    /// when article `n`'s is on `hosts[n]`.
    private func pictures(on hosts: [String], silent: Set<String> = [], timeout: Duration) async throws -> [Bool] {
        let entries = hosts.enumerated().map { index, host in
            """
            <item><guid isPermaLink="false">\(index)</guid><title>Article \(index)</title>
            <description>&lt;img src="https://\(host)/\(index).png"&gt; Text</description></item>
            """
        }
        let line = ThinLine(feed: """
            <rss><channel><title>E</title><image><url>https://feed.example.com/icon.png</url></image>\(entries.joined())</channel></rss>
            """, silent: silent)
        let connector = RSSConnector(client: line, resolver: .testing(line, timeout: timeout))
        let page = try await connector.fetch(Refresher.request(for: source, direction: .newer, cursor: nil, now: Date()), from: source)
        return page.items.map { !$0.media.isEmpty }
    }

    /// The line can bring all 70 in a second and a half. Asked for all together,
    /// none is whole within its own second, and the store keeps an article
    /// as it first came, so each would be without its picture for good.
    @Test func manyNewArticlesStillGetTheirPictures() async throws {
        let found = try await pictures(on: Array(repeating: "cdn.example.com", count: 70), timeout: .seconds(1))
        #expect(found.count == 70)
        #expect(found.filter { $0 }.count == 70)
    }

    /// Pages that come at once, each naming a picture without its size, and
    /// pictures that take `each` seconds, or for ever on a silent host.
    private struct SlowPictures: HTTPClient {
        let each: Double

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.badURL) }

        func send(_ request: URLRequest, followingRedirectsOnlyTo allowed: @escaping @Sendable (URL) -> Bool) async throws -> (Data, HTTPURLResponse) {
            try await send(request)
        }

        func sendNotingMove(_ request: URLRequest, upTo limit: Int, following allowed: @escaping @Sendable (_ from: URL, _ to: URL) async throws -> Bool) async throws -> (data: Data, response: HTTPURLResponse, movedTo: URL?) {
            throw URLError(.badURL)
        }

        func send(_ request: URLRequest, upTo limit: Int, at address: [UInt8]) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [:])!
            guard url.pathExtension == "png" else {
                let picture = "https://\(url.host()!)\(url.path()).png"
                return (Data("<meta property=\"og:title\" content=\"T\"><meta property=\"og:image\" content=\"\(picture)\">".utf8), response)
            }
            try await Task.sleep(for: .seconds(url.host() == "silent.example.com" ? 60 : each))
            return (MediaFixtures.png(width: 800, height: 600), response)
        }
    }

    private func cards(_ urls: [String], timeout: Duration) async -> [Item.LinkCard?] {
        let resolver = MediaResolver.testing(SlowPictures(each: 0.4), timeout: timeout)
        return await withTaskGroup(of: (Int, Item.LinkCard?).self) { group in
            for (index, url) in urls.enumerated() { group.addTask { (index, await resolver.card(for: url)) } }
            var cards = [Item.LinkCard?](repeating: nil, count: urls.count)
            for await (index, card) in group { cards[index] = card }
            return cards
        }
    }

    /// The fourth lot of eight begins after a second, which is all a card
    /// waits for its picture once the lookup has its turn.
    @Test func manyLinkCardsStillGetTheirPictures() async {
        let found = await cards((0..<32).map { "https://site.example.com/\($0)" }, timeout: .seconds(1))
        #expect(found.filter { $0?.image != nil }.count == 32)
    }

    @Test func aSilentPictureStillLeavesTheCardItsTitle() async {
        let start = ContinuousClock.now
        let found = await cards((0..<20).map { "https://silent.example.com/\($0)" }, timeout: .milliseconds(200))
        #expect(found.allSatisfy { $0?.title == "T" && $0?.image == nil })
        #expect(ContinuousClock.now - start < .seconds(3))
    }

    /// Pictures on a server that never answers take every turn for a while,
    /// but don't hold the feed up for long, nor cost another its picture.
    @Test func aServerThatNeverAnswersDoesNotHoldUpTheRest() async throws {
        let start = ContinuousClock.now
        let found = try await pictures(on: Array(repeating: "silent.example.com", count: 200) + ["cdn.example.com"],
                                       silent: ["silent.example.com"], timeout: .milliseconds(200))
        #expect(found.last == true)
        #expect(found.filter { $0 }.count == 1)
        #expect(ContinuousClock.now - start < .seconds(3))
    }
}

@Suite struct ReadingResponses {
    private func read(_ text: String, limit: Int = 1_000, in pieces: Int = 1) throws -> HTTPResponseReader {
        var reader = HTTPResponseReader(limit: limit)
        let bytes = Data(text.utf8)
        let size = max(1, bytes.count / pieces)
        var start = 0
        while start < bytes.count, !reader.isDone {
            try reader.feed(bytes[start..<min(start + size, bytes.count)])
            start += size
        }
        if !reader.isDone { try reader.finish() }
        return reader
    }

    @Test func readsALengthDelimitedBody() throws {
        let reader = try read("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 5\r\n\r\nhelloEXTRA", in: 7)
        #expect(reader.status == 200)
        #expect(reader.headers["content-type"] == "text/html")
        #expect(reader.body == Data("hello".utf8))
    }

    @Test func undoesChunkedEncodingAcrossPieces() throws {
        let text = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5;ext=1\r\nhello\r\n7\r\n, world\r\n0\r\n\r\n"
        for pieces in [1, 3, text.utf8.count] {
            #expect(try read(text, in: pieces).body == Data("hello, world".utf8))
        }
    }

    @Test func stopsAtTheLimit() throws {
        let reader = try read("HTTP/1.1 200 OK\r\n\r\n" + String(repeating: "x", count: 500), limit: 64)
        #expect(reader.isDone && reader.body.count == 64)
    }

    @Test func redirectsKeepTheirLocation() throws {
        let reader = try read("HTTP/1.1 301 Moved\r\nLocation: /next\r\nContent-Length: 0\r\n\r\n")
        #expect(reader.status == 301)
        #expect(reader.headers["location"] == "/next")
    }

    @Test func earlyHintsAreSkipped() throws {
        let text = "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\npage"
        for pieces in [1, 5, text.utf8.count] {
            let reader = try read(text, in: pieces)
            #expect(reader.status == 200)
            #expect(reader.headers["link"] == nil)
            #expect(reader.body == Data("page".utf8))
        }
        let endless = String(repeating: "HTTP/1.1 103 Early Hints\r\n\r\n", count: 20)
        #expect(throws: HTTPResponseReader.Malformed.self) { try read(endless) }
    }

    @Test func brokenResponsesThrow() {
        #expect(throws: HTTPResponseReader.Malformed.self) { try read("SSH-2.0-OpenSSH\r\n\r\n") }
        #expect(throws: HTTPResponseReader.Malformed.self) { try read("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nshort") }
        #expect(throws: HTTPResponseReader.Malformed.self) { try read("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n") }
    }
}

/// Real lookups over the network, for a Mac: `INFLUX_LIVE_NETWORK=1 swift test --filter LiveLookups`
/// (`FLUX_LIVE_NETWORK=1` still works).
@Suite(.enabled(if: ["INFLUX_LIVE_NETWORK", "FLUX_LIVE_NETWORK"].contains { ProcessInfo.processInfo.environment[$0] == "1" }))
struct LiveLookups {
    @Test func pinnedLookupsReadRealPages() async throws {
        let card = await MediaResolver(client: URLSession.shared).card(for: "https://www.apple.com/")
        #expect(card?.title.isEmpty == false)
    }

    @Test func aPinnedAddressStillHasToProveTheName() async throws {
        // Another site's address can't answer for www.apple.com: its certificate won't match.
        let other = try #require(PublicAddress.addresses(of: "example.com")?.first { $0.count == 4 })
        await #expect(throws: (any Error).self) {
            _ = try await URLSession.shared.send(URLRequest(url: URL(string: "https://www.apple.com/")!, timeoutInterval: 5), upTo: 1_000, at: other)
        }
    }
}

@Suite struct MigratingMedia {
    @Test func itemsStoredBeforeSizedMediaStillDecode() throws {
        let db = try DatabaseQueue()
        try Schema.migrator.migrate(db, upTo: "v2: source fetch state")
        try db.write { db in
            try db.execute(sql: "INSERT INTO source (id, kind, title, colorIndex) VALUES ('s', 'mastodonHome', 'S', 0)")
            try db.execute(sql: """
                INSERT INTO item (sourceID, remoteID, kind, mergeKey, authorName, authorHandle, body, publishedAt, fetchedAt, sortDate, mediaAspect)
                VALUES ('s', '1', 'post', 'k', 'A', '@a', 'b', '2026-10-24 00:00:00.000', '2026-10-24 00:00:00.000', '2026-10-24 00:00:00.000', 1.5)
                """)
        }
        try Schema.migrator.migrate(db)
        let item = try db.read { try Item.fetchOne($0) }
        #expect(item?.media == [])
    }
}

@Suite struct MigratingViewerState {
    @Test func postsStoredBeforeViewerStateAskBeforeActing() throws {
        let db = try DatabaseQueue()
        try Schema.migrator.migrate(db, upTo: "v5: booster ID")
        try db.write { db in
            try db.execute(sql: "INSERT INTO source (id, kind, title, colorIndex) VALUES ('s', 'mastodonHome', 'S', 0)")
            try db.execute(sql: "INSERT INTO source (id, kind, title, colorIndex) VALUES ('r', 'rss', 'R', 1)")
            for (source, id, kind) in [("s", "1", "post"), ("r", "2", "article")] {
                try db.execute(sql: """
                    INSERT INTO item (sourceID, remoteID, kind, mergeKey, authorName, authorHandle, body, publishedAt, fetchedAt, sortDate)
                    VALUES (?, ?, ?, ?, 'A', '@a', 'b', '2026-10-24 00:00:00.000', '2026-10-24 00:00:00.000', '2026-10-24 00:00:00.000')
                    """, arguments: [source, id, kind, "k\(id)"])
            }
        }
        try Schema.migrator.migrate(db)
        let items = try db.read { try Item.order(Column("remoteID")).fetchAll($0) }
        var unconfirmed = Item.Viewer()
        unconfirmed.unconfirmed = true
        #expect(items.map(\.viewer) == [unconfirmed, nil])
        #expect(items.map(\.links) == [[], []])
    }
}
