import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The one way connectors reach the network, so tests can answer with
/// recorded responses instead.
public protocol HTTPClient: Sendable {
    /// Sends `request` and returns the body and response whatever the
    /// status; a request that gets no answer throws `ConnectorError.offline`.
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)

    /// Like `send`, for lookups of links other people posted: connects to
    /// exactly `address`, which the caller has checked is public, while
    /// still verifying the certificate for the URL's host; stops reading the
    /// body after `limit` bytes; and never follows a redirect (the 3xx
    /// response is returned, so the caller can check where it leads).
    func send(_ request: URLRequest, upTo limit: Int, at address: [UInt8]) async throws -> (Data, HTTPURLResponse)

    /// Like `send`, for a feed, which anyone can write. The body is read
    /// up to `limit` bytes and no further: a longer one throws
    /// `ConnectorError.badResponse`, so no body is held whole only to be
    /// refused. A redirect is followed only when `allowed` accepts it,
    /// given the address that answered and the address it names; one that
    /// is refused throws `.badResponse` too. `allowed` may take its time
    /// (it may look a name up), and when it can't tell it throws, which
    /// fails the fetch with what it threw. A redirect to http is followed
    /// over https, since Influx makes no cleartext loads. `movedTo` is
    /// where the redirects that began the chain lead, when every one of
    /// them was permanent (301 or 308), and nil otherwise.
    func sendNotingMove(_ request: URLRequest, upTo limit: Int, following allowed: @escaping @Sendable (_ from: URL, _ to: URL) async throws -> Bool) async throws -> (data: Data, response: HTTPURLResponse, movedTo: URL?)

    /// Like `send`, for requests that carry a credential: follows a
    /// redirect only to a URL `allowed` accepts, and otherwise returns the
    /// 3xx response, so the credential never reaches another server. Every
    /// client implements this itself, since one that falls back on `send`
    /// would carry the credential wherever `send` follows.
    func send(_ request: URLRequest, followingRedirectsOnlyTo allowed: @escaping @Sendable (URL) -> Bool) async throws -> (Data, HTTPURLResponse)

    /// Like `send`, for requests that carry a token and should never be
    /// redirected anywhere (every Sammy request): no redirect is followed,
    /// so the request goes to exactly one URL, and a 3xx answer other than
    /// 304 throws `ConnectorError.badResponse`. URLSession would otherwise
    /// replay the `Authorization` header to wherever a redirect leads
    /// before the caller sees the answer.
    func sendRefusingRedirects(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// How long a read of a Mastodon or Bluesky account waits for its server to
/// say anything, in seconds: half of what a request waits by default, so a
/// server that has died holds the reader's refresh up half as long. Only
/// reads are cut short. A reply or a token exchange given up on may have
/// been carried out, so asking again could post it twice or spend a
/// refresh token twice.
enum AccountReads {
    static let timeout: TimeInterval = 30
}

extension HTTPClient {
    /// Fails closed: a client that falls back on `send` would read a body
    /// of any length and follow every redirect, so one that doesn't say
    /// how it bounds a feed isn't asked for one.
    public func sendNotingMove(_ request: URLRequest, upTo limit: Int, following allowed: @escaping @Sendable (_ from: URL, _ to: URL) async throws -> Bool) async throws -> (data: Data, response: HTTPURLResponse, movedTo: URL?) {
        throw ConnectorError.badResponse("this client can't bound a feed")
    }

    /// Fails closed: a client that doesn't say how it refuses redirects
    /// isn't trusted with a request that must not be redirected.
    public func sendRefusingRedirects(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw ConnectorError.badResponse("this client can't refuse redirects")
    }
}

extension URLSession: HTTPClient {
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await self.data(for: request)
        } catch is URLError {
            throw ConnectorError.offline
        }
        guard let http = response as? HTTPURLResponse else {
            throw ConnectorError.badResponse("not an HTTP response")
        }
        return (data, http)
    }

    /// The session feeds are fetched with. Its delegate reads each body as
    /// it arrives and is asked about each redirect (`FeedLoader`), and it
    /// keeps nothing from one fetch to the next: no cookies, no
    /// credentials, no cache. A feed is public and anyone can write one,
    /// so a fetch carries nothing that a server set on an earlier one.
    public static let feeds = FeedLoader.session(.ephemeral)

    /// `data(for:)` hands over a whole body whatever its length, and its
    /// delegate isn't shown the body arriving, so a feed is fetched as a
    /// task of a session whose delegate is a `FeedLoader`. `feeds` is one.
    /// Any other session lends its configuration (its protocol classes
    /// included) to a session made for this one fetch.
    public func sendNotingMove(_ request: URLRequest, upTo limit: Int, following allowed: @escaping @Sendable (_ from: URL, _ to: URL) async throws -> Bool) async throws -> (data: Data, response: HTTPURLResponse, movedTo: URL?) {
        if let loader = delegate as? FeedLoader {
            return try await loader.send(request, in: self, upTo: limit, following: allowed)
        }
        let loader = FeedLoader()
        let session = URLSession(configuration: FeedLoader.keepingNothing(configuration), delegate: loader, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await loader.send(request, in: session, upTo: limit, following: allowed)
    }

    #if canImport(FoundationNetworking)
    /// Fails, as pinned requests do: this URLSession follows redirects with
    /// no per-request check, and Influx only runs on Apple platforms, where
    /// the one below checks each. InfluxKit is only tested here.
    public func send(_ request: URLRequest, followingRedirectsOnlyTo allowed: @escaping @Sendable (URL) -> Bool) async throws -> (Data, HTTPURLResponse) {
        throw ConnectorError.badResponse("checked redirects need URLSession's task delegate")
    }

    /// FoundationNetworking has no per-task delegate, so the request goes
    /// through a session of its own, made from this one's configuration
    /// (its protocol classes included), whose delegate refuses every
    /// redirect.
    public func sendRefusingRedirects(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let refusing = URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
        defer { refusing.finishTasksAndInvalidate() }
        let (data, response): (Data, URLResponse) = try await withCheckedThrowingContinuation { continuation in
            refusing.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error is URLError ? ConnectorError.offline : error)
                } else if let response {
                    continuation.resume(returning: (data ?? Data(), response))
                } else {
                    continuation.resume(throwing: ConnectorError.offline)
                }
            }.resume()
        }
        guard let http = response as? HTTPURLResponse else {
            throw ConnectorError.badResponse("not an HTTP response")
        }
        try HTTPRedirects.refuse(http)
        return (data, http)
    }
    #else
    public func send(_ request: URLRequest, followingRedirectsOnlyTo allowed: @escaping @Sendable (URL) -> Bool) async throws -> (Data, HTTPURLResponse) {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await self.data(for: request, delegate: RedirectFilter(allowed: allowed))
        } catch is URLError {
            throw ConnectorError.offline
        }
        guard let http = response as? HTTPURLResponse else {
            throw ConnectorError.badResponse("not an HTTP response")
        }
        return (data, http)
    }

    public func sendRefusingRedirects(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, http) = try await send(request, followingRedirectsOnlyTo: { _ in false })
        try HTTPRedirects.refuse(http)
        return (data, http)
    }
    #endif

    /// URLSession resolves names itself, so this makes its own connection
    /// (`PinnedRequest`) where Network.framework is available, and fails
    /// elsewhere: Influx only runs on Apple platforms, and InfluxKit is only
    /// tested on others.
    public func send(_ request: URLRequest, upTo limit: Int, at address: [UInt8]) async throws -> (Data, HTTPURLResponse) {
        #if canImport(Network)
        try await PinnedRequest.send(request, to: address, upTo: limit)
        #else
        throw ConnectorError.badResponse("pinned requests need Network.framework")
        #endif
    }
}

/// Reads feeds for a URLSession, as its delegate. A session's delegate is
/// shown each piece of a body as it arrives, so it can stop at a limit
/// instead of holding whatever a server sends, and it is asked before each
/// redirect is followed. One loader serves every fetch of its session.
final class FeedLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private typealias Answer = (data: Data, response: URLResponse?, movedTo: URL?)

    /// One fetch under way.
    private final class Load {
        let limit: Int
        var redirects: FeedRedirects
        var body = Data()
        /// Why the fetch was stopped: its body passed the limit, a
        /// redirect was refused, or the rule couldn't tell about one.
        var failure: ConnectorError?
        let continuation: CheckedContinuation<Answer, any Error>

        init(limit: Int, redirects: FeedRedirects, continuation: CheckedContinuation<Answer, any Error>) {
            self.limit = limit
            self.redirects = redirects
            self.continuation = continuation
        }
    }

    private let lock = NSLock()
    /// The fetches under way, by task. A fetch is taken out to be
    /// answered, so each is answered once.
    private var loads: [Int: Load] = [:]

    /// A session that fetches feeds: `configuration`, keeping nothing
    /// between fetches, with a loader as its delegate.
    static func session(_ configuration: URLSessionConfiguration) -> URLSession {
        URLSession(configuration: keepingNothing(configuration), delegate: FeedLoader(), delegateQueue: nil)
    }

    /// `configuration` with nowhere to keep cookies, credentials or
    /// responses, and no cookie sent or taken.
    static func keepingNothing(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        // A copy, so the session that lent its configuration keeps its own.
        let configuration = configuration.copy() as? URLSessionConfiguration ?? .ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return configuration
    }

    /// `HTTPClient.sendNotingMove` for `session`, whose delegate this is.
    func send(_ request: URLRequest, in session: URLSession, upTo limit: Int,
              following allowed: @escaping @Sendable (_ from: URL, _ to: URL) async throws -> Bool) async throws -> (data: Data, response: HTTPURLResponse, movedTo: URL?) {
        let task = session.dataTask(with: request)
        let id = task.taskIdentifier
        let answer: Answer = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    loads[id] = Load(limit: limit, redirects: FeedRedirects(allowed: allowed), continuation: continuation)
                }
                // Cancelled before it began: the handler below ran when
                // there was nothing yet to answer.
                if Task.isCancelled {
                    task.cancel()
                    stop(id)
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
            stop(id)
        }
        guard let http = answer.response as? HTTPURLResponse else {
            throw ConnectorError.badResponse("not an HTTP response")
        }
        return (answer.data, http, answer.movedTo)
    }

    private func take(_ id: Int) -> Load? {
        lock.withLock { loads.removeValue(forKey: id) }
    }

    /// The tasks whose fetches are under way. Tests ask the loader about a
    /// redirect of one, as its session would.
    var tasksUnderWay: [Int] {
        lock.withLock { Array(loads.keys) }
    }

    /// Answers a cancelled fetch at once, as a request that got no answer,
    /// without waiting for the session to say the task has ended.
    private func stop(_ id: Int) {
        take(id)?.continuation.resume(throwing: ConnectorError.offline)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let isOver = lock.withLock {
            guard let load = loads[dataTask.taskIdentifier], load.failure == nil else { return false }
            guard load.body.count + data.count <= load.limit else {
                load.failure = .bodyOver(load.limit)
                load.body = Data()
                return true
            }
            load.body.append(data)
            return false
        }
        // The rest of the body is never read.
        if isOver { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let load = take(task.taskIdentifier) else { return }
        if let failure = load.failure {
            load.continuation.resume(throwing: failure)
        } else if error != nil {
            // No answer, whatever the reason: no network, a timeout, DNS,
            // a connection that broke.
            load.continuation.resume(throwing: ConnectorError.offline)
        } else {
            load.continuation.resume(returning: (load.body, task.response, load.redirects.movedTo))
        }
    }

    /// The request that follows a redirect of the task `id`, or nil to
    /// stop at it; the fetch then fails as one whose redirect was refused,
    /// or with what the rule threw.
    ///
    /// The rule may wait, for a name to resolve, so the lock is not held
    /// while it is asked: every other fetch of the session goes on. A
    /// task is sent its redirects one at a time, so its chain is taken
    /// out, asked and put back. A fetch that ended in the meantime has
    /// nothing to put it back into, and its redirect is not followed.
    func following(_ response: HTTPURLResponse, inTask id: Int, with request: URLRequest) async -> URLRequest? {
        guard var redirects = lock.withLock({ loads[id]?.redirects }) else { return nil }
        var next: URLRequest?
        var failure: ConnectorError?
        do {
            next = try await redirects.next(after: response, proposed: request)
            if next == nil { failure = HTTPRedirects.refused(response.statusCode) }
        } catch {
            failure = error as? ConnectorError ?? .offline
        }
        return lock.withLock {
            guard let load = loads[id] else { return nil }
            load.redirects = redirects
            if let failure { load.failure = load.failure ?? failure }
            return next
        }
    }

    // The same question in each platform's form: FoundationNetworking asks
    // with a completion handler only.
    #if canImport(FoundationNetworking)
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let id = task.taskIdentifier
        Task { completionHandler(await following(response, inTask: id, with: request)) }
    }
    #else
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        await following(response, inTask: task.taskIdentifier, with: request)
    }
    #endif
}

/// The redirects of one feed fetch. The real session's delegate and the
/// tests' client both ask it, so its rules are tested where there is no
/// network. Public so a client of another platform (the sync server's)
/// follows a feed's redirects by the same rules.
public struct FeedRedirects: Sendable {
    private let allowed: @Sendable (URL, URL) async throws -> Bool
    /// Where the permanent redirects that began the chain lead.
    public private(set) var movedTo: URL?
    private var stillPermanent = true

    public init(allowed: @escaping @Sendable (_ from: URL, _ to: URL) async throws -> Bool) {
        self.allowed = allowed
    }

    /// The request to send after `response` named `proposed`'s address, or
    /// nil for a redirect that is refused; throws what the rule throws
    /// when it can't tell. An http address is asked for over https. A
    /// request that goes on to another origin leaves its validators
    /// behind: `If-None-Match` and `If-Modified-Since` repeat what the
    /// first server said, and are no other server's to see.
    public mutating func next(after response: HTTPURLResponse, proposed: URLRequest) async throws -> URLRequest? {
        guard let from = response.url, let named = proposed.url else { return nil }
        let to = HTTPRedirects.upgraded(named) ?? named
        guard try await allowed(from, to) else { return nil }
        var next = proposed
        next.url = to
        if HTTPRedirects.origin(of: from) != HTTPRedirects.origin(of: to) {
            next.setValue(nil, forHTTPHeaderField: "If-None-Match")
            next.setValue(nil, forHTTPHeaderField: "If-Modified-Since")
        }
        if stillPermanent, HTTPRedirects.isPermanent(response.statusCode) {
            movedTo = to
        } else {
            stillPermanent = false
        }
        return next
    }
}

#if !canImport(FoundationNetworking)
/// Follows only the redirects its check accepts; refusing one hands the
/// 3xx response back as the answer.
private final class RedirectFilter: NSObject, URLSessionTaskDelegate, Sendable {
    private let allowed: @Sendable (URL) -> Bool

    init(allowed: @escaping @Sendable (URL) -> Bool) {
        self.allowed = allowed
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url, allowed(url) else { return nil }
        return request
    }
}
#endif

#if canImport(FoundationNetworking)
/// Refuses every redirect, so the 3xx response is the answer.
private final class RefuseRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
#endif

/// Rules shared by every client that follows redirects.
enum HTTPRedirects {
    /// Throws for a redirect that `sendRefusingRedirects` was handed back
    /// instead of following: any 3xx but 304, which is an answer.
    static func refuse(_ response: HTTPURLResponse) throws {
        if (300..<400).contains(response.statusCode), response.statusCode != 304 {
            throw refused(response.statusCode)
        }
    }

    /// What a fetch fails with when a redirect it was sent isn't followed.
    static func refused(_ status: Int) -> ConnectorError {
        .badResponse("refused a redirect (HTTP \(status))")
    }

    static func isPermanent(_ status: Int) -> Bool {
        status == 301 || status == 308
    }

    /// A URL's origin as text: its scheme, host and port, with the
    /// scheme's own port left out. Nil without a scheme or a host.
    static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let standard = scheme == "https" ? 443 : scheme == "http" ? 80 : nil
        guard let port = url.port, port != standard else { return "\(scheme)://\(host)" }
        return "\(scheme)://\(host):\(port)"
    }

    /// The https form of an http URL, or nil for any other.
    static func upgraded(_ url: URL) -> URL? {
        guard url.scheme?.lowercased() == "http", var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = "https"
        if components.port == 80 { components.port = nil }
        return components.url
    }
}

extension ConnectorError {
    /// What a fetch fails with when the body is longer than the `limit`
    /// bytes its reader takes.
    static func bodyOver(_ limit: Int) -> ConnectorError {
        .badResponse("a body over \(limit) bytes")
    }
}
