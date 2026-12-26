import Foundation

// The request and response bodies of Influx Sync, the optional server that
// fetches a reader's feeds and gives every device one list. The contract is
// public (docs/sync-contract.md); the server builds the same types from
// this package, so the app and the server are held to the same bytes by
// the fixtures in Tests/InfluxKitTests/Fixtures/SyncContract.
//
// Every body is JSON coded by `SyncServiceCoding`, the one place that fixes
// how dates and keys are written.

public enum SyncServiceContract {
    /// The version of the paths: every path starts with `/v<version>/`.
    /// A later version of the document that only adds endpoints, events
    /// or members keeps it (docs/sync-contract.md, "Versions").
    public static let version = 1

    /// How many bytes of UTF-8 a sign-in's nonce has, in the clear
    /// (`SessionRequest.nonce`).
    public static let nonceLength = 16...256

    /// The paths of the endpoints this version defines.
    public enum Path {
        /// `POST` signs a device in; `DELETE` signs this device out.
        public static let session = "/v1/session"
        /// PUT obtains an invitation, POST exchanges it for a new session.
        public static let keychain = "/v1/session/keychain"
        /// `DELETE` deletes the reader and everything the server holds for them.
        public static let reader = "/v1/reader"
        /// `PUT` replaces the reader's feed list.
        public static let feeds = "/v1/feeds"
        /// `GET` reads served articles after a cursor.
        public static let articles = "/v1/articles"
        /// `GET` holds the change stream (`text/event-stream`).
        public static let events = "/v1/events"
        /// `PUT` saves and deletes sealed places; `GET` reads them after a
        /// cursor.
        public static let places = "/v1/places"
    }

    /// The bounds the server holds sealed places to (`SealedPlaceChanges`).
    public enum PlaceLimit {
        /// A place's ID: 64 lowercase hex digits.
        public static let idLength = 64
        /// The most bytes one sealed place may have.
        public static let sealedBytes = 4096
        /// The most saves and deletions together in one `PUT`.
        public static let changes = 64
        /// The most places the server keeps for one reader, deletions
        /// included. Room is made by dropping the oldest deletions.
        public static let perReader = 1024
        /// The most places one `GET` returns.
        public static let page = 200

        /// Whether `id` is a place ID: 64 lowercase hex digits.
        public static func isID(_ id: String) -> Bool {
            id.utf8.count == idLength && id.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
        }
    }
}

/// `GET /v1/articles?after=<cursor>&limit=<n>`: the next articles of the
/// reader's feeds, in the order the server stored them.
public struct ArticlePage: Codable, Sendable, Hashable {
    public var articles: [Served]
    /// The cursor for the next request. Opaque to the app: it is only ever
    /// sent back as `after`.
    public var next: String
    /// The feeds of the reader's list that the server can't reach and
    /// hands back, in the form it keeps them, sorted: the name gives it no
    /// address, or none that is public. The device fetches them itself
    /// and leaves them out of the lists it sends. Left out when there are
    /// none, and by a server that predates it (contract version 3).
    public var unreachable: [String]?
    /// On the final empty page, publisher values by feed address. These
    /// travel from the fetcher to the device only.
    public var publishers: [String: Publisher]?

    public struct Publisher: Codable, Sendable, Hashable {
        public var title: String?
        public var icon: String?

        public init(title: String?, icon: String?) {
            self.title = title
            self.icon = icon
        }
    }

    public init(articles: [Served], next: String, unreachable: [String]? = nil) {
        self.articles = articles
        self.next = next
        self.unreachable = unreachable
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

/// An invitation for iCloud Keychain. Only the issuing server can
/// exchange it, and only while the original Apple session is active.
public struct KeychainInvitation: Codable, Sendable, Equatable {
    public let user: String
    public let grant: String

    public init(user: String, grant: String) {
        self.user = user
        self.grant = grant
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

// MARK: Places

/// One sealed place, as the server holds it and hands it back. The server
/// can't open it: it is sealed with a key only the reader's devices hold
/// (ADR 0053).
public struct SealedPlace: Codable, Sendable, Hashable {
    /// The place's ID, which the devices derive from the key and the
    /// record's name; the server sees only 64 hex digits.
    public var id: String
    /// The sealed record, base64 in JSON.
    public var sealed: Data
    /// The server's change tag: opaque, and sent back with the next save.
    public var tag: String

    public init(id: String, sealed: Data, tag: String) {
        self.id = id
        self.sealed = sealed
        self.tag = tag
    }
}

/// One save in a `PUT /v1/places`.
public struct SealedPlaceSave: Codable, Sendable, Hashable {
    public var id: String
    public var sealed: Data
    /// The tag of the copy this device last had, or nil for a place it
    /// believes is new. The save is taken only when it names the server's
    /// copy; otherwise the server's copy comes back to merge.
    public var tag: String?

    public init(id: String, sealed: Data, tag: String?) {
        self.id = id
        self.sealed = sealed
        self.tag = tag
    }
}

/// `PUT /v1/places`: saves and deletions, at most
/// `SyncServiceContract.PlaceLimit.changes` together.
public struct SealedPlaceChanges: Codable, Sendable, Hashable {
    public var save: [SealedPlaceSave]
    /// IDs to delete, whatever the server's copy.
    public var delete: [String]

    public init(save: [SealedPlaceSave], delete: [String]) {
        self.save = save
        self.delete = delete
    }
}

/// The answer to `PUT /v1/places`: each save and deletion is in one list.
public struct SealedPlaceResult: Codable, Sendable, Hashable {
    /// A save the server took, with its new tag.
    public struct Saved: Codable, Sendable, Hashable {
        public var id: String
        public var tag: String

        public init(id: String, tag: String) {
            self.id = id
            self.tag = tag
        }
    }

    /// The reader's cursors immediately before and after one transaction
    /// containing only successful saves. Older servers omit this.
    public struct Advance: Codable, Sendable, Hashable {
        public var previous: String
        public var next: String

        public init(previous: String, next: String) {
            self.previous = previous
            self.next = next
        }
    }

    public var advance: Advance?
    public var saved: [Saved]
    /// The server's copy of each place whose save named another tag.
    public var conflicts: [SealedPlace]
    /// Saves with a tag for a place the server doesn't have: sent again
    /// without one.
    public var unknown: [String]
    /// Deletions done.
    public var deleted: [String]

    public init(saved: [Saved] = [], conflicts: [SealedPlace] = [], unknown: [String] = [], deleted: [String] = []) {
        self.saved = saved
        self.conflicts = conflicts
        self.unknown = unknown
        self.deleted = deleted
    }
}

/// `GET /v1/places?after=<cursor>&limit=<n>`: the places changed after the
/// cursor, in the order the server changed them.
public struct SealedPlacePage: Codable, Sendable, Hashable {
    public var places: [SealedPlace]
    /// The IDs of places deleted after the cursor.
    public var deleted: [String]
    /// The cursor for the next request; opaque, as `ArticlePage.next`.
    public var next: String

    public init(places: [SealedPlace], deleted: [String], next: String) {
        self.places = places
        self.deleted = deleted
        self.next = next
    }
}

/// The change stream (`GET /v1/events`, `text/event-stream`). Each event's
/// `data` is one JSON object; comments are keepalives.
public enum SyncServiceEvent {
    /// Sent once the stream is subscribed. Its data is `{}`. The server
    /// doesn't replay, so a device reads the articles and the places after
    /// its cursors on every `ready`.
    public static let ready = "ready"
    /// A feed of the reader gained articles. Its data is `FeedChanged`.
    public static let feedChanged = "feed.changed"
    /// One of the reader's devices saved or deleted a place. Its data is
    /// `{}`: a device reads the places after its cursor.
    public static let placeChanged = "place.changed"

    /// The data of a `feed.changed` event.
    public struct FeedChanged: Codable, Sendable, Hashable {
        /// The feed's address, as in `Served.feed`.
        public var feed: String

        public init(feed: String) {
            self.feed = feed
        }
    }
}
