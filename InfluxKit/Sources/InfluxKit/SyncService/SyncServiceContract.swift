import Foundation

// The request and response bodies of Influx Sync, the optional server that
// fetches a reader's feeds and gives every device one list. The contract is
// public (docs/sync-contract.md); the server builds the same types from
// this package, so the app and the server are held to the same bytes by
// the fixtures in Tests/InfluxKitTests/Fixtures/SyncContract.
//
// Every body is JSON coded by `SyncServiceCoding`, the one place that fixes
// how dates and keys are written.

/// Facts about the contract itself.
public enum SyncServiceContract {
    /// The contract version these types describe. Every path starts with
    /// `/v<version>/`.
    public static let version = 1

    /// How many bytes of UTF-8 a sign-in's nonce has, in the clear
    /// (`SessionRequest.nonce`).
    public static let nonceLength = 16...256

    /// The paths of the endpoints this version defines.
    public enum Path {
        /// `POST` signs a device in; `DELETE` signs this device out.
        public static let session = "/v1/session"
        /// `DELETE` deletes the reader and everything the server holds for them.
        public static let reader = "/v1/reader"
        /// `PUT` replaces the reader's feed list.
        public static let feeds = "/v1/feeds"
        /// `GET` reads served articles after a cursor.
        public static let articles = "/v1/articles"
        /// `GET` holds the change stream (`text/event-stream`).
        public static let events = "/v1/events"
    }
}

/// `GET /v1/articles?after=<cursor>&limit=<n>`: the next articles of the
/// reader's feeds, in the order the server stored them.
public struct ArticlePage: Codable, Sendable, Hashable {
    public var articles: [Served]
    /// The cursor for the next request. Opaque to the app: it is only ever
    /// sent back as `after`.
    public var next: String

    public init(articles: [Served], next: String) {
        self.articles = articles
        self.next = next
    }
}

/// One article as the server holds it.
public struct Served: Codable, Sendable, Hashable {
    /// The article as `RSSConnector` made it on the server: its merge key,
    /// its dates and its sized media. The server leaves `id` out and sets
    /// `sourceID` to the feed's address; a device files the item under its
    /// own source for that feed.
    public var item: Item
    /// The feed's address, which names the source.
    public var feed: String
    /// When the server first stored the article: its one position. A
    /// feed's first fetch keeps each article at its own time instead.
    public var arrivedAt: Date

    public init(item: Item, feed: String, arrivedAt: Date) {
        self.item = item
        self.feed = feed
        self.arrivedAt = arrivedAt
    }
}

/// `PUT /v1/feeds`: the reader's whole feed list, replacing the last one.
public struct FeedList: Codable, Sendable, Hashable {
    /// Each feed's address.
    public var feeds: [String]

    public init(feeds: [String]) {
        self.feeds = feeds
    }
}

/// `POST /v1/session`: a device signs in with Sign in with Apple.
public struct SessionRequest: Codable, Sendable, Hashable {
    /// The identity token Sign in with Apple returned to the app. The
    /// server takes each identity token once.
    public var identityToken: String
    /// The nonce, in the clear: 16 to 256 bytes of UTF-8. The app gave
    /// Sign in with Apple the lowercase hexadecimal SHA-256 of these bytes
    /// as the request's nonce, so the token's `nonce` claim is that hash
    /// (`SyncServiceContract.nonceLength`).
    public var nonce: String

    public init(identityToken: String, nonce: String) {
        self.identityToken = identityToken
        self.nonce = nonce
    }
}

/// The optional body of `DELETE /v1/reader`: a new Sign in with Apple
/// result, taken just before the deletion. The server checks the token as
/// it does at sign-in, and it must name the same Apple account as the
/// reader. The server then uses the authorization code to end the app's
/// authorization at Apple. Without this body, the reader is deleted all the
/// same, but the authorization stays until the person ends it in their
/// Apple account's settings.
public struct ReaderDeletion: Codable, Sendable, Hashable {
    /// The identity token of the new Sign in with Apple result.
    public var identityToken: String
    /// That sign-in's nonce, in the clear, as in `SessionRequest.nonce`.
    public var nonce: String
    /// The authorization code of the same result. Apple takes it once,
    /// within five minutes.
    public var authorizationCode: String

    public init(identityToken: String, nonce: String, authorizationCode: String) {
        self.identityToken = identityToken
        self.nonce = nonce
        self.authorizationCode = authorizationCode
    }
}

/// The answer to `POST /v1/session`.
public struct SessionResponse: Codable, Sendable, Hashable {
    /// The device session: the bearer token of every later request from
    /// this device. The server keeps only its SHA-256.
    public var session: String
    public var reader: SyncReader

    public init(session: String, reader: SyncReader) {
        self.session = session
        self.reader = reader
    }
}

/// The reader a device session belongs to.
public struct SyncReader: Codable, Sendable, Hashable {
    /// The server's own ID for the reader. It names no person.
    public var id: String

    public init(id: String) {
        self.id = id
    }
}

/// Every error answer: `{"error": "<code>"}`, with an HTTP status that
/// agrees with the code.
public struct SyncServiceErrorBody: Codable, Sendable, Hashable {
    public var error: SyncServiceErrorCode

    public init(error: SyncServiceErrorCode) {
        self.error = error
    }
}

/// An error code. Kept as text, so a code a later server adds still
/// decodes here; the app treats one it doesn't know by its HTTP status.
public struct SyncServiceErrorCode: RawRepresentable, Codable, Sendable, Hashable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// 400: the body or a parameter is malformed.
    public static let badRequest = Self(rawValue: "bad_request")
    /// 401: no device session, or one the server doesn't hold.
    public static let unauthorized = Self(rawValue: "unauthorized")
    /// 404: no such endpoint or object.
    public static let notFound = Self(rawValue: "not_found")
    /// 405: the endpoint exists but not with this method.
    public static let methodNotAllowed = Self(rawValue: "method_not_allowed")
    /// 413: the body is larger than the endpoint takes.
    public static let tooLarge = Self(rawValue: "too_large")
    /// 429: too many requests; `Retry-After` says when to try again.
    public static let rateLimited = Self(rawValue: "rate_limited")
    /// 500: the server failed.
    public static let serverError = Self(rawValue: "server_error")
    /// 503: the server can't answer now; try again later.
    public static let unavailable = Self(rawValue: "unavailable")

    /// The codes this build knows.
    public static let known: [Self] = [
        .badRequest, .unauthorized, .notFound, .methodNotAllowed, .tooLarge,
        .rateLimited, .serverError, .unavailable, .subscriptionRequired, .purchaseRefused,
    ]
}

/// The change stream (`GET /v1/events`, `text/event-stream`). Each event's
/// `data` is one JSON object; comments are keepalives.
public enum SyncServiceEvent {
    /// Sent once the stream is subscribed. Its data is `{}`. The server
    /// doesn't replay, so a device reads the articles after its cursor on
    /// every `ready`.
    public static let ready = "ready"
    /// A feed of the reader gained articles. Its data is `FeedChanged`.
    public static let feedChanged = "feed.changed"

    /// The data of a `feed.changed` event.
    public struct FeedChanged: Codable, Sendable, Hashable {
        /// The feed's address, as in `Served.feed`.
        public var feed: String

        public init(feed: String) {
            self.feed = feed
        }
    }
}
