import Foundation
import Testing
@testable import InfluxKit

/// The Influx Sync contract files (Fixtures/SyncContract): each decodes to
/// the value it stands for, and each value encodes back to the same JSON
/// with the same date strings. The server's tests read the same files.
private enum SyncContract {
    static func data(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures/SyncContract"))
        return try Data(contentsOf: url)
    }

    static func decode<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try SyncServiceCoding.decoder().decode(type, from: data(name))
    }

    /// JSON text in one canonical form, so two documents compare by what
    /// they say, not by spacing or key order.
    static func canonical(_ json: Data) throws -> Data {
        let object = try JSONSerialization.jsonObject(with: json, options: [.fragmentsAllowed])
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed])
    }

    /// Decodes `name` as `T`, checks it is `expected`, and checks that
    /// encoding it gives the file's JSON back.
    static func roundTrip<T: Codable & Equatable>(_ name: String, as expected: T) throws {
        let decoded = try decode(T.self, name)
        #expect(decoded == expected)
        let encoded = try SyncServiceCoding.encoder().encode(decoded)
        #expect(try canonical(encoded) == canonical(data(name)), "\(name) does not encode back to itself")
        #expect(try SyncServiceCoding.decoder().decode(T.self, from: encoded) == expected)
    }

    static func date(_ text: String) throws -> Date {
        try #require(SyncServiceCoding.parse(text))
    }

    static let feed = "https://example.com/feed.xml"
}

@Suite struct SyncServiceContractTests {
    @Test func articlePage() throws {
        let first = Item(
            sourceID: SyncContract.feed, remoteID: "https://example.com/2026/11/first-article", kind: .article,
            mergeKey: "https://example.com/2026/11/first-article",
            authorName: "Example Journal", authorHandle: "example.com", authorAvatar: "https://example.com/icon.png",
            title: "The first article", body: "The opening of the first article, as plain text.",
            url: "https://example.com/2026/11/first-article",
            publishedAt: try SyncContract.date("2026-11-30T21:15:00.000Z"),
            fetchedAt: try SyncContract.date("2026-12-01T08:00:00.000Z")
        )
        let picture = try #require(Item.Media(
            kind: .image, url: "https://example.com/images/lighthouse.jpg", width: 1200, height: 800,
            altText: "A lighthouse at dusk"))
        let second = Item(
            sourceID: SyncContract.feed, remoteID: "tag:example.com,2026:second-article", kind: .article,
            mergeKey: "tag:example.com,2026:second-article",
            authorName: "A. Writer", authorHandle: "example.com", authorAvatar: "https://example.com/icon.png",
            title: "The second article", body: "The opening of the second article, with a picture.",
            url: "https://example.com/2026/12/second-article",
            publishedAt: try SyncContract.date("2026-12-01T08:10:00.000Z"),
            fetchedAt: try SyncContract.date("2026-12-01T08:15:03.417Z"),
            media: [picture],
            links: [Item.Link(start: 4, length: 7, url: "https://example.com/about")]
        )
        let page = ArticlePage(articles: [
            Served(item: first, feed: SyncContract.feed, arrivedAt: try SyncContract.date("2026-11-30T21:15:00.000Z")),
            Served(item: second, feed: SyncContract.feed, arrivedAt: try SyncContract.date("2026-12-01T08:15:03.417Z")),
        ], next: "c2VxOjQy")
        try SyncContract.roundTrip("article-page.json", as: page)
        // The first fetch keeps an article at its own time.
        #expect(page.articles[0].arrivedAt == page.articles[0].item.publishedAt)
    }

    @Test func caughtUpPage() throws {
        try SyncContract.roundTrip("article-page-caught-up.json", as: ArticlePage(articles: [], next: "c2VxOjQy"))
    }

    /// Version 3: a page names the reader's feeds the server handed back.
    /// A page without the member, from a server that predates it, names none.
    @Test func pageWithFeedsHandedBack() throws {
        try SyncContract.roundTrip("article-page-unreachable.json", as: ArticlePage(
            articles: [], next: "c2VxOjQy", unreachable: ["https://intranet.example.com/feed.xml"]))
        let older = try SyncServiceCoding.decoder().decode(ArticlePage.self, from: SyncContract.data("article-page-caught-up.json"))
        #expect(older.unreachable == nil)
    }

    @Test func feedList() throws {
        try SyncContract.roundTrip("feed-list.json", as: FeedList(feeds: [
            "https://example.com/feed.xml", "https://example.com/blog/atom.xml",
        ]))
    }

    @Test func session() throws {
        try SyncContract.roundTrip("keychain-invitation.json", as: KeychainInvitation(
            user: "example-user", grant: String(repeating: "A", count: 43)))
        try SyncContract.roundTrip("session-request.json", as: SessionRequest(
            identityToken: "header.payload.signature", nonce: "nonce-0123456789"))
        try SyncContract.roundTrip("session-response.json", as: SessionResponse(
            session: "session-0123456789", reader: SyncReader(id: "reader-0001")))
        #expect(SyncServiceContract.nonceLength.contains("nonce-0123456789".utf8.count))
    }

    @Test func subscription() throws {
        let token = "11111111-2222-4333-8444-555555555555"
        let active = SyncSubscription(accountToken: token, required: true, active: true, expiresAt: try SyncContract.date("2026-12-31T09:30:00.000Z"))
        try SyncContract.roundTrip("subscription.json", as: active)
        #expect(active.serves && active.accountTokenUUID == UUID(uuidString: token))
        let none = SyncSubscription(accountToken: token, required: true, active: false, expiresAt: nil)
        try SyncContract.roundTrip("subscription-none.json", as: none)
        #expect(!none.serves)
        try SyncContract.roundTrip("purchase-request.json", as: PurchaseRequest(
            signedTransaction: "header.payload.signature"))
        try SyncContract.roundTrip("error-subscription-required.json", as: SyncServiceErrorBody(error: .subscriptionRequired))
        try SyncContract.roundTrip("error-purchase-refused.json", as: SyncServiceErrorBody(error: .purchaseRefused))
        #expect(SyncServiceErrorCode.known.contains(.subscriptionRequired) && SyncServiceErrorCode.known.contains(.purchaseRefused))
    }

    @Test func readerDeletion() throws {
        try SyncContract.roundTrip("reader-deletion.json", as: ReaderDeletion(
            identityToken: "header.payload.signature", nonce: "nonce-9876543210", authorizationCode: "code-0123456789"))
    }

    @Test func errors() throws {
        try SyncContract.roundTrip("error-unauthorized.json", as: SyncServiceErrorBody(error: .unauthorized))
        // A code a later server adds still reads, and isn't one this build knows.
        let later = SyncServiceErrorBody(error: SyncServiceErrorCode(rawValue: "a_code_from_a_later_server"))
        try SyncContract.roundTrip("error-unknown.json", as: later)
        #expect(!SyncServiceErrorCode.known.contains(later.error))
        #expect(Set(SyncServiceErrorCode.known.map(\.rawValue)).count == SyncServiceErrorCode.known.count)
    }

    @Test func places() throws {
        let ids = [
            "1efba325b2a5e042d615fa1c0346fddd9fac8421739717d51b1690ff8a47c151",
            "5c03d7e12952398f99df7400551d4bd61bcc8fcc4eeea05cc93e9081ba13bc19",
            "e1275ea3817126b0d74cb0401c7a45fc61b24cef8fb073be3ff28c6b951f23c3",
            "ae884ea40c6397ad87e9dc479094ddaf99ac4b6b2e65120b63c23758bad762cf",
        ]
        #expect(ids.allSatisfy(SyncServiceContract.PlaceLimit.isID))
        func sealed(_ text: String) throws -> Data { try #require(Data(base64Encoded: text)) }
        let one = try sealed("AVpaWlpaWlpaesh7jlLu+QHtD6DXUwh1npUtOL2pIPTzB5ad8RuX1y7bONTDKnMsOB787G8wPyo9")
        let two = try sealed("AVpaWlpaWlpazM3xC7LPcGOj7SjHA+JNyz/TnlJ4yVDnbx0XxpsLe9h+5i19KlwXk5RyweX7/FCG")
        let three = try sealed("AVpaWlpaWlpaWxXPC0s3fiSP5q61ZapCDUL4inhAZUgAteMS0Zrw49hHmocACReRj02N4KYLTlRx")
        let four = try sealed("AVpaWlpaWlpaBzdJ4JKFqtv5bbORU30HTmWWhUZRaj6dBX5tBOJRF8R6a5ROz70rz3ApZnu0HBi8")
        try SyncContract.roundTrip("place-changes.json", as: SealedPlaceChanges(
            save: [SealedPlaceSave(id: ids[0], sealed: one, tag: nil), SealedPlaceSave(id: ids[1], sealed: two, tag: "41")],
            delete: [ids[3]]))
        try SyncContract.roundTrip("place-result.json", as: SealedPlaceResult(
            saved: [.init(id: ids[0], tag: "58")], conflicts: [SealedPlace(id: ids[1], sealed: three, tag: "57")],
            unknown: [], deleted: [ids[3]]))
        try SyncContract.roundTrip("place-page.json", as: SealedPlacePage(
            places: [SealedPlace(id: ids[2], sealed: four, tag: "42"), SealedPlace(id: ids[0], sealed: one, tag: "58")],
            deleted: [ids[3]], next: "59"))
    }

    @Test func events() throws {
        try SyncContract.roundTrip("event-feed-changed.json", as: SyncServiceEvent.FeedChanged(feed: SyncContract.feed))

        var parser = ServerSentEventParser()
        let events = try parser.push(Array(SyncContract.data("events.txt")))
        let named = events.compactMap { event -> (String, String)? in
            if case let .event(name, data) = event { return (name, data) }
            return nil
        }
        #expect(named.map(\.0) == [SyncServiceEvent.ready, SyncServiceEvent.feedChanged, SyncServiceEvent.placeChanged])
        #expect(named[2].1 == "{}")
        #expect(named[0].1 == "{}")
        let changed = try SyncServiceCoding.decoder().decode(SyncServiceEvent.FeedChanged.self, from: Data(named[1].1.utf8))
        #expect(changed.feed == SyncContract.feed)
        #expect(events.contains(.comment("keepalive")))
    }

    /// Every millisecond writes back as it was read, so a position never
    /// drifts by passing through a device or the server.
    @Test func everyMillisecondRoundTrips() throws {
        for millisecond in 0..<1000 {
            let text = "2026-12-05T10:00:59.\(String(format: "%03d", millisecond))Z"
            let date = try SyncContract.date(text)
            #expect(SyncServiceCoding.format(date) == text)
            let encoded = try SyncServiceCoding.encoder().encode([date])
            #expect(String(decoding: encoded, as: UTF8.self) == "[\"\(text)\"]")
        }
    }

    @Test func datesAreUTCWithMilliseconds() throws {
        #expect(SyncServiceCoding.format(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00.000Z")
        // Rounded to the nearest millisecond, carrying into the second.
        #expect(SyncServiceCoding.format(Date(timeIntervalSince1970: 1.9996)) == "1970-01-01T00:00:02.000Z")
        #expect(SyncServiceCoding.format(Date(timeIntervalSince1970: -0.25)) == "1969-12-31T23:59:59.750Z")
        // Read without fractional seconds, or with an offset, as the instant named.
        #expect(try SyncContract.date("2026-12-05T10:00:00Z") == SyncContract.date("2026-12-05T10:00:00.000Z"))
        #expect(try SyncContract.date("2026-12-05T11:00:00.500+01:00") == SyncContract.date("2026-12-05T10:00:00.500Z"))
        #expect(SyncServiceCoding.parse("2026-12-05T10:00:00") == nil)
        #expect(SyncServiceCoding.parse("yesterday") == nil)
        #expect(throws: DecodingError.self) {
            try SyncServiceCoding.decoder().decode([Date].self, from: Data(#"["2026-12-05"]"#.utf8))
        }
    }

    @Test func encoderSortsKeysAndLeavesSlashes() throws {
        let encoded = try SyncServiceCoding.encoder().encode(SessionResponse(session: "s/1", reader: SyncReader(id: "r")))
        #expect(String(decoding: encoded, as: UTF8.self) == #"{"reader":{"id":"r"},"session":"s/1"}"#)
    }
}
