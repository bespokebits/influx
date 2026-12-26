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
        case .refused(let status, _): .badResponse("Influx Premium: HTTP \(status)")
        case .serverError(let status): .badResponse("Influx Premium: HTTP \(status)")
        case .badResponse(let reason): .badResponse("Influx Premium: \(reason)")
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
    private let previewStore: InfluxStore?

    /// Recheck queued work at the point of use, even before the UI has
    /// observed a change from another device.
    func enabled() async -> Bool {
        guard let previewStore else { return true }
        return (try? await previewStore.premiumEnabled()) == true
    }

    /// The most articles asked for in one page.
    public static let pageLimit = 500
    /// A connection to the change stream that sends nothing for this long
    /// has died quietly. The server sends a keepalive more often.
    public static let idleTimeout: TimeInterval = 60

    public init(server: URL, sessions: any SyncServiceSessionProvider, http: any HTTPClient = URLSession.shared, previewStore: InfluxStore? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.server = server
        self.sessions = sessions
        self.http = http
        self.previewStore = previewStore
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

    /// `PUT /v1/feeds`: replaces the reader's feed list with `feeds`. With
    /// `session`, the request is that reader's and no other's (`send`).
    public func putFeeds(_ feeds: [String], as session: SyncServiceSession? = nil) async throws(SyncServiceError) {
        var request = URLRequest(url: url(SyncServiceContract.Path.feeds))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try SyncServiceCoding.encoder().encode(FeedList(feeds: feeds))
        } catch {
            throw .badResponse("feed list")
        }
        _ = try await send(request, as: session)
    }

    /// `GET /v1/articles?after=<cursor>&limit=<n>`: the articles the server
    /// stored after `cursor`, oldest first; from the start without one.
    /// With `session`, the request is that reader's and no other's (`send`).
    public func articles(after cursor: String?, limit: Int = pageLimit,
                         as session: SyncServiceSession? = nil) async throws(SyncServiceError) -> ArticlePage {
        var query = [URLQueryItem]()
        if let cursor { query.append(URLQueryItem(name: "after", value: cursor)) }
        query.append(URLQueryItem(name: "limit", value: String(max(1, limit))))
        var request = URLRequest(url: url(SyncServiceContract.Path.articles, query: query))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data = try await send(request, as: session)
        do {
            return try SyncServiceCoding.decoder().decode(ArticlePage.self, from: data)
        } catch {
            throw .badResponse("not an article page")
        }
    }

    // MARK: Places

    /// `PUT /v1/places`: saves and deletes sealed places. With `session`,
    /// the request is that reader's and no other's (`send`).
    public func putPlaces(_ changes: SealedPlaceChanges, as session: SyncServiceSession? = nil) async throws(SyncServiceError) -> SealedPlaceResult {
        var request = URLRequest(url: url(SyncServiceContract.Path.places))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            request.httpBody = try SyncServiceCoding.encoder().encode(changes)
        } catch {
            throw .badResponse("places")
        }
        let data = try await send(request, as: session)
        do {
            return try SyncServiceCoding.decoder().decode(SealedPlaceResult.self, from: data)
        } catch {
            throw .badResponse("not a place answer")
        }
    }

    /// `GET /v1/places?after=<cursor>&limit=<n>`: the places changed after
    /// `cursor`; from the start without one.
    public func places(after cursor: String?, limit: Int = SyncServiceContract.PlaceLimit.page,
                       as session: SyncServiceSession? = nil) async throws(SyncServiceError) -> SealedPlacePage {
        var query = [URLQueryItem]()
        if let cursor { query.append(URLQueryItem(name: "after", value: cursor)) }
        query.append(URLQueryItem(name: "limit", value: String(max(1, limit))))
        var request = URLRequest(url: url(SyncServiceContract.Path.places, query: query))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data = try await send(request, as: session)
        do {
            return try SyncServiceCoding.decoder().decode(SealedPlacePage.self, from: data)
        } catch {
            throw .badResponse("not a place page")
        }
    }

    // MARK: The change stream

    /// The change stream's request (`GET /v1/events`), with the session it
    /// carries, or nil when this device has none.
    public func eventsRequest() async -> (request: URLRequest, session: SyncServiceSession)? {
        guard await enabled(), let session = await sessions.session() else { return nil }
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

    // MARK: The reader session

    /// `POST /v1/session`: signs this device in with the result of a Sign
    /// in with Apple request whose nonce was `nonce`'s hash. The request
    /// carries no session. The caller keeps what comes back.
    public func signIn(identityToken: String, nonce: SyncServiceNonce) async throws(SyncServiceError) -> SessionResponse {
        var request = URLRequest(url: url(SyncServiceContract.Path.session))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            request.httpBody = try SyncServiceCoding.encoder().encode(SessionRequest(identityToken: identityToken, nonce: nonce.value))
        } catch {
            throw .badResponse("session request")
        }
        return try await newSession(request)
    }

    func invitation(for session: SyncServiceSession) async throws -> KeychainInvitation {
        var request = URLRequest(url: url(SyncServiceContract.Path.keychain))
        request.httpMethod = "PUT"
        let result = try await send(request, as: session)
        let invitation = try SyncServiceCoding.decoder().decode(KeychainInvitation.self, from: result)
        guard !invitation.user.isEmpty, invitation.grant.utf8.count == 43 else {
            throw SyncServiceError.badResponse("invalid invitation")
        }
        return invitation
    }

    func join(_ invitation: KeychainInvitation) async throws -> SessionResponse {
        var request = URLRequest(url: url(SyncServiceContract.Path.keychain))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try SyncServiceCoding.encoder().encode(invitation)
        return try await newSession(request)
    }

    /// A late answer or a failed keychain write must not leave a usable
    /// session behind. Never use the current session for this request.
    func discard(_ answer: SessionResponse) async {
        var request = URLRequest(url: url(SyncServiceContract.Path.session))
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(answer.session)", forHTTPHeaderField: "Authorization")
        // The caller may already be cancelled, so use a fresh task.
        await Task { [request] in _ = try? await exchange(request) }.value
    }

    private func newSession(_ request: URLRequest) async throws(SyncServiceError) -> SessionResponse {
        let (data, response) = try await exchange(request)
        // No session went with it, so a 401 refuses the token, not a session.
        try Self.check(response, data: data, now: now())
        let answer: SessionResponse
        do {
            answer = try SyncServiceCoding.decoder().decode(SessionResponse.self, from: data)
        } catch {
            throw .badResponse("not a session")
        }
        guard !answer.session.isEmpty, !answer.reader.id.isEmpty else { throw .badResponse("an empty session") }
        return answer
    }

    /// `DELETE /v1/session`: the server forgets this device's session.
    public func signOut() async throws(SyncServiceError) {
        var request = URLRequest(url: url(SyncServiceContract.Path.session))
        request.httpMethod = "DELETE"
        _ = try await send(request)
    }

    /// `DELETE /v1/reader`: the server deletes the reader and everything it
    /// holds for them, and ends every device's session. `deletion`, from a
    /// Sign in with Apple result taken just before, lets the server end the
    /// app's authorization at Apple too.
    ///
    /// With `deletion`, a 401 can mean the new result was refused (another
    /// Apple account, a token used before) while the session still holds,
    /// and nothing was deleted. So a 401 here throws `.refused(status: 401,
    /// …)` and leaves the session to the next request, which tells.
    public func deleteReader(_ deletion: ReaderDeletion?) async throws(SyncServiceError) {
        var request = URLRequest(url: url(SyncServiceContract.Path.reader))
        request.httpMethod = "DELETE"
        if let deletion {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            do {
                request.httpBody = try SyncServiceCoding.encoder().encode(deletion)
            } catch {
                throw .badResponse("reader deletion")
            }
        }
        _ = try await send(request, refusalForgetsSession: deletion == nil)
    }

    // MARK: Sending

    /// Sends `request` with the session, refusing redirects, and returns
    /// the body of a 2xx answer. Any other status throws what it means; a
    /// 401 also tells the session's provider, unless `refusalForgetsSession`
    /// is false, when it throws `.refused(status: 401, …)` instead.
    ///
    /// Without `bound`, the request carries the session the device holds
    /// when it is sent. With it, the request carries that session and no
    /// other: when the device no longer holds it (it signed out, or in as
    /// another reader, since the caller read it), nothing is sent and this
    /// throws `.signedOut`, and a sign-in that lands after that check
    /// still can't put its token on this request. So work that began as
    /// one reader never reaches the server as another.
    func send(_ request: URLRequest, as bound: SyncServiceSession? = nil,
              refusalForgetsSession: Bool = true) async throws(SyncServiceError) -> Data {
        guard let session = await sessions.session(), bound == nil || bound == session else { throw .signedOut }
        var request = request
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await exchange(request)
        if response.statusCode == 401 {
            guard refusalForgetsSession else { throw .refused(status: 401, code: Self.errorCode(in: data)) }
            await sessions.refused(session)
            throw .signedOut
        }
        try Self.check(response, data: data, now: now())
        return data
    }

    /// Sends `request` as it is to the server, refusing redirects, and
    /// returns the answer whatever its status, once it is sure the answer
    /// came from the server's own origin at the request's path.
    private func exchange(_ request: URLRequest) async throws(SyncServiceError) -> (Data, HTTPURLResponse) {
        guard let url = request.url, ServerAddress.isSameOrigin(url, server) else {
            throw .badResponse("not on the server")
        }
        var request = request
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(RSSConnector.userAgent, forHTTPHeaderField: "User-Agent")
        let data: Data, response: HTTPURLResponse
        do {
            guard await enabled() else { throw CancellationError() }
            (data, response) = try await http.sendRefusingRedirects(request)
        } catch ConnectorError.offline {
            throw .offline
        } catch let error as ConnectorError {
            throw .badResponse(String(describing: error))
        } catch {
            throw .offline
        }
        guard isFromServer(response, for: request) else { throw .badResponse("answered from another address") }
        return (data, response)
    }

    /// What a status other than 2xx means. A 401 is `.signedOut`.
    private static func check(_ response: HTTPURLResponse, data: Data, now: Date) throws(SyncServiceError) {
        switch response.statusCode {
        case 200..<300:
            return
        case 401:
            throw .signedOut
        case 429, 503:
            throw .retryLater(ConnectorError.retryAfter(response, now: now))
        case 400..<500:
            throw .refused(status: response.statusCode, code: errorCode(in: data))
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
