import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A device's session with Influx Sync: the bearer token `POST /v1/session`
/// gave it, and the reader it belongs to.
public struct SyncServiceSession: Sendable, Hashable {
    /// The bearer token of every request from this device.
    public var token: String
    /// The server's ID for the reader (`SyncReader.id`).
    public var readerID: String

    public init(token: String, readerID: String) {
        self.token = token
        self.readerID = readerID
    }
}

/// Where the device's session with Influx Sync comes from. The app keeps
/// it (signing in to the server is the app's); InfluxKit only asks for it
/// and says when the server refused it.
public protocol SyncServiceSessionProvider: Sendable {
    /// The session this device holds now, or nil when it isn't signed in
    /// to the server.
    func session() async -> SyncServiceSession?
    /// The server refused `session` (401): it no longer holds it. The
    /// provider forgets it, unless it holds a newer one already.
    func refused(_ session: SyncServiceSession) async
}

/// Why a request to Influx Sync failed. Every error is told by its HTTP
/// status, whatever code its body names, so a code a later server adds
/// is handled as its status says (`docs/sync-contract.md`).
public enum SyncServiceError: Error, Sendable, Hashable {
    /// No session, or one the server no longer holds (401).
    case signedOut
    /// The server didn't answer.
    case offline
    /// Too many requests (429), or the server can't answer now (503): not
    /// before this date, when the server gave one.
    case retryLater(Date?)
    /// The server refused the request as it was (any other 4xx); `code`
    /// is the body's, when it had one.
    case refused(status: Int, code: String?)
    /// The server failed (5xx, but 503).
    case serverError(status: Int)
    /// An answer that isn't what the contract says.
    case badResponse(String)

    /// How a source shows this when its feed is read from the server.
    var connectorError: ConnectorError {
        switch self {
        case .signedOut: .unauthorized
        case .offline: .offline
        case .retryLater(let until): .rateLimited(retryAfter: until)
        case .refused(let status, _): .badResponse("Influx Sync: HTTP \(status)")
        case .serverError(let status): .badResponse("Influx Sync: HTTP \(status)")
        case .badResponse(let reason): .badResponse("Influx Sync: \(reason)")
        }
    }
}

/// Requests to Influx Sync, as `docs/sync-contract.md` fixes them. Each
/// carries the device's session in its `Authorization` header, goes only
/// to the server's own origin, and follows no redirect, so the session is
/// never sent anywhere else.
public struct SyncServiceClient: Sendable {
    /// The server's origin, such as `https://sync.example.com`.
    public let server: URL
    public let sessions: any SyncServiceSessionProvider
    let http: any HTTPClient
    let now: @Sendable () -> Date

    /// The most articles asked for in one page.
    public static let pageLimit = 200
    /// A connection to the change stream that sends nothing for this long
    /// has died quietly. The server sends a keepalive more often.
    public static let idleTimeout: TimeInterval = 60

    public init(server: URL, sessions: any SyncServiceSessionProvider, http: any HTTPClient = URLSession.shared,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.server = server
        self.sessions = sessions
        self.http = http
        self.now = now
    }

    func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(url: server, resolvingAgainstBaseURL: false) ?? URLComponents()
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        components.fragment = nil
        return components.url ?? server
    }

    // MARK: Feeds

    /// `PUT /v1/feeds`: replaces the reader's feed list with `feeds`.
    public func putFeeds(_ feeds: [String]) async throws(SyncServiceError) {
        var request = URLRequest(url: url(SyncServiceContract.Path.feeds))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try SyncServiceCoding.encoder().encode(FeedList(feeds: feeds))
        } catch {
            throw .badResponse("feed list")
        }
        _ = try await send(request)
    }

    /// `GET /v1/articles?after=<cursor>&limit=<n>`: the articles the server
    /// stored after `cursor`, oldest first; from the start without one.
    public func articles(after cursor: String?, limit: Int = pageLimit) async throws(SyncServiceError) -> ArticlePage {
        var query = [URLQueryItem]()
        if let cursor { query.append(URLQueryItem(name: "after", value: cursor)) }
        query.append(URLQueryItem(name: "limit", value: String(max(1, limit))))
        var request = URLRequest(url: url(SyncServiceContract.Path.articles, query: query))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data = try await send(request)
        do {
            return try SyncServiceCoding.decoder().decode(ArticlePage.self, from: data)
        } catch {
            throw .badResponse("not an article page")
        }
    }

    // MARK: The change stream

    /// The change stream's request (`GET /v1/events`), with the session it
    /// carries, or nil when this device has none.
    public func eventsRequest() async -> (request: URLRequest, session: SyncServiceSession)? {
        guard let session = await sessions.session() else { return nil }
        var request = URLRequest(url: url(SyncServiceContract.Path.events), cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: Self.idleTimeout)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(RSSConnector.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        return (request, session)
    }

    /// Whether `response` came from the server's own origin, at `request`'s
    /// path, as it does when nothing redirected it.
    func isFromServer(_ response: HTTPURLResponse, for request: URLRequest) -> Bool {
        guard let url = response.url, let sent = request.url else { return false }
        return ServerAddress.isSameOrigin(url, server) && url.path == sent.path
    }

    // MARK: Sending

    /// Sends `request` with the session, refusing redirects, and returns
    /// the body of a 2xx answer. Any other status throws what it means; a
    /// 401 also tells the session's provider.
    func send(_ request: URLRequest) async throws(SyncServiceError) -> Data {
        guard let url = request.url, ServerAddress.isSameOrigin(url, server) else {
            throw .badResponse("not on the server")
        }
        guard let session = await sessions.session() else { throw .signedOut }
        var request = request
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        request.setValue(RSSConnector.userAgent, forHTTPHeaderField: "User-Agent")
        let data: Data, response: HTTPURLResponse
        do {
            (data, response) = try await http.sendRefusingRedirects(request)
        } catch ConnectorError.offline {
            throw .offline
        } catch let error as ConnectorError {
            throw .badResponse(String(describing: error))
        } catch {
            throw .offline
        }
        guard isFromServer(response, for: request) else { throw .badResponse("answered from another address") }
        switch response.statusCode {
        case 200..<300:
            return data
        case 401:
            await sessions.refused(session)
            throw .signedOut
        case 429, 503:
            throw .retryLater(ConnectorError.retryAfter(response, now: now()))
        case 400..<500:
            throw .refused(status: response.statusCode, code: Self.errorCode(in: data))
        case 500..<600:
            throw .serverError(status: response.statusCode)
        default:
            throw .badResponse("HTTP \(response.statusCode)")
        }
    }

    /// The code an error body names, known or not; nil for a body that
    /// isn't the contract's error.
    static func errorCode(in data: Data) -> String? {
        (try? SyncServiceCoding.decoder().decode(SyncServiceErrorBody.self, from: data))?.error.rawValue
    }
}
