#if DEBUG
// A stand-in Influx Sync and Sign in with Apple, for UI tests and the app's
// own tests. Compiled into debug builds only (Debug and Test), so no build
// that ships can be pointed at it, or at any server but the one its build
// setting names.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import InfluxKit

enum SyncServiceStub {
    /// The stand-in's address. Nothing is sent there: the stand-in answers
    /// in the process.
    static let server = URL(string: "https://sync.example.com")!

    /// `-InfluxSyncServiceStub YES`, with the sample timeline, shows the
    /// Influx Sync section against the stand-in, for UI tests.
    static var isRequested: Bool { UserDefaults.standard.bool(forKey: "InfluxSyncServiceStub") }
    /// `-InfluxSyncServiceStubApple failed` (or `cancelled`) makes the
    /// stand-in Sign in with Apple fail that way.
    static var appleFailure: AppleSignInFailure? {
        switch UserDefaults.standard.string(forKey: "InfluxSyncServiceStubApple") {
        case "failed": .failed
        case "cancelled": .cancelled
        default: nil
        }
    }

    /// The feed the stand-in serves an article of.
    static let feed = "https://example.com/feed.xml"
}

/// Sign in with Apple in a debug run: a result whose token names the nonce
/// hash it was given, or the failure it was told.
struct StubAppleSignIn: AppleIDSignIn {
    var failure: AppleSignInFailure?

    func signIn(nonce: String) async throws(AppleSignInFailure) -> AppleIDResult {
        if let failure { throw failure }
        return AppleIDResult(identityToken: Self.token(for: nonce), authorizationCode: "code-stub")
    }

    static func token(for nonce: String) -> String { "header.\(nonce).signature" }
}

/// A server in the process that keeps the contract's reader session and
/// feeds: it checks each sign-in's nonce against its token as the server
/// does, hands out sessions, takes the feed list, and serves one article
/// for `SyncServiceStub.feed` once that feed is on the list.
final class StubSyncServer: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: Set<String> = []
    private var issued = 0
    private var feeds: [String] = []
    private var _deleted = 0
    private var _requests: [String] = []
    /// When set, every request after it fails as unreachable.
    var offline: Bool {
        get { lock.withLock { _offline } }
        set { lock.withLock { _offline = newValue } }
    }
    private var _offline = false

    /// Each request as "METHOD /path", oldest first.
    var requests: [String] { lock.withLock { _requests } }
    var deleted: Int { lock.withLock { _deleted } }
    var feedList: [String] { lock.withLock { feeds } }

    /// The one article the stand-in serves, stored a minute before `now`,
    /// so the retention window keeps it.
    static func article(now: Date = Date()) -> Served {
        let at = now.addingTimeInterval(-60)
        let item = Item(sourceID: SyncServiceStub.feed, remoteID: "https://example.com/served", kind: .article,
                        mergeKey: "https://example.com/served", authorName: "Example", authorHandle: "example.com",
                        title: "Served by Influx Sync", body: "An article Influx Sync served.", url: "https://example.com/served",
                        publishedAt: at, fetchedAt: at)
        return Served(item: item, feed: SyncServiceStub.feed, arrivedAt: at)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (status, body) = try answer(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        return (body, response)
    }

    func send(_ request: URLRequest, upTo limit: Int, at address: [UInt8]) async throws -> (Data, HTTPURLResponse) {
        try await send(request)
    }

    func send(_ request: URLRequest, followingRedirectsOnlyTo allowed: @escaping @Sendable (URL) -> Bool) async throws -> (Data, HTTPURLResponse) {
        try await send(request)
    }

    func sendRefusingRedirects(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await send(request)
    }

    private static func error(_ status: Int, _ code: String) -> (Int, Data) {
        (status, Data(#"{"error":"\#(code)"}"#.utf8))
    }

    private func answer(_ request: URLRequest) throws -> (Int, Data) {
        try lock.withLock {
            let method = request.httpMethod ?? "GET"
            let path = request.url?.path ?? ""
            _requests.append("\(method) \(path)")
            if _offline { throw ConnectorError.offline }
            let bearer = request.value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst("Bearer ".count)) }
            if !(method == "POST" && path == SyncServiceContract.Path.session) {
                guard let bearer, sessions.contains(bearer) else { return Self.error(401, "unauthorized") }
            }
            switch (method, path) {
            case ("POST", SyncServiceContract.Path.session):
                let body = try SyncServiceCoding.decoder().decode(SessionRequest.self, from: request.httpBody ?? Data())
                guard body.identityToken == StubAppleSignIn.token(for: SyncServiceNonce.hash(body.nonce)) else {
                    return Self.error(401, "unauthorized")
                }
                issued += 1
                let token = "stub-session-\(issued)"
                sessions.insert(token)
                return (200, try SyncServiceCoding.encoder().encode(SessionResponse(session: token, reader: SyncReader(id: "reader-stub"))))
            case ("DELETE", SyncServiceContract.Path.session):
                if let bearer { sessions.remove(bearer) }
                return (204, Data())
            case ("DELETE", SyncServiceContract.Path.reader):
                if let body = request.httpBody, !body.isEmpty {
                    let deletion = try SyncServiceCoding.decoder().decode(ReaderDeletion.self, from: body)
                    guard deletion.identityToken == StubAppleSignIn.token(for: SyncServiceNonce.hash(deletion.nonce)) else {
                        return Self.error(401, "unauthorized")
                    }
                }
                sessions.removeAll()
                feeds = []
                _deleted += 1
                return (204, Data())
            case ("PUT", SyncServiceContract.Path.feeds):
                feeds = try SyncServiceCoding.decoder().decode(FeedList.self, from: request.httpBody ?? Data()).feeds
                return (204, Data())
            case ("GET", SyncServiceContract.Path.articles):
                let after = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "after" }?.value
                let served = feeds.contains(SyncServiceStub.feed) && after == nil ? [Self.article()] : []
                let page = InfluxKit.ArticlePage(articles: served, next: served.isEmpty ? (after ?? "seq:0") : "seq:1")
                return (200, try SyncServiceCoding.encoder().encode(page))
            default:
                return Self.error(404, "not_found")
            }
        }
    }
}
#endif
