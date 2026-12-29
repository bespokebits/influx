import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import InfluxKit

func form(_ request: URLRequest) -> [String: String] {
    var components = URLComponents()
    components.percentEncodedQuery = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
    return Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
}

/// Answers requests with canned responses, for connector tests, and keeps
/// every request it was sent.
final class FakeHTTPClient: HTTPClient, @unchecked Sendable {
    struct Response {
        var status: Int = 200
        var headers: [String: String] = [:]
        var body: Data = Data()

        init(status: Int = 200, headers: [String: String] = [:], body: Data = Data()) {
            self.status = status
            self.headers = headers
            self.body = body
        }

        init(status: Int = 200, headers: [String: String] = [:], text: String) {
            self.init(status: status, headers: headers, body: Data(text.utf8))
        }
    }

    private let lock = NSLock()
    private var handler: @Sendable (URLRequest) throws -> Response
    enum Phase { case beforeSend, beforeReply }
    private let pause: (@Sendable (URLRequest, Phase) async -> Void)?
    private var _requests: [URLRequest] = []
    private var _addresses: [[UInt8]] = []
    private var _silentHosts: Set<String> = []

    /// Hosts that take a request and never answer it.
    var silentHosts: Set<String> {
        get { lock.withLock { _silentHosts } }
        set { lock.withLock { _silentHosts = newValue } }
    }

    /// The address each pinned request was sent to, oldest first.
    var addresses: [[UInt8]] {
        lock.withLock { _addresses }
    }

    /// Every request sent so far, oldest first.
    var requests: [URLRequest] {
        lock.withLock { _requests }
    }

    init(pause: (@Sendable (URLRequest, Phase) async -> Void)? = nil,
         _ handler: @escaping @Sendable (URLRequest) throws -> Response) {
        self.pause = pause
        self.handler = handler
    }

    /// Answers each URL from `routes`, and anything else with a 404.
    convenience init(routes: [String: Response]) {
        self.init { request in
            routes[request.url?.absoluteString ?? ""] ?? Response(status: 404)
        }
    }

    func respond(_ handler: @escaping @Sendable (URLRequest) throws -> Response) {
        lock.withLock { self.handler = handler }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let handler = lock.withLock {
            _requests.append(request)
            return self.handler
        }
        await pause?(request, .beforeSend)
        try await silence(for: request)
        let response = try handler(request)
        await pause?(request, .beforeReply)
        let http = HTTPURLResponse(url: request.url!, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: response.headers)!
        return (response.body, http)
    }

    private var _bodyLimits: [Int] = []

    /// Byte limits passed to the transport, before any truncation by the caller.
    var bodyLimits: [Int] {
        lock.withLock { _bodyLimits }
    }

    /// Fakes never follow redirects, so this only notes the address and
    /// cuts the body short.
    func send(_ request: URLRequest, upTo limit: Int, at address: [UInt8]) async throws -> (Data, HTTPURLResponse) {
        lock.withLock {
            _addresses.append(address)
            _bodyLimits.append(limit)
        }
        let (data, response) = try await send(request)
        return (data.prefix(limit), response)
    }

    /// Waits, for a host in `silentHosts`, until the caller gives up.
    private func silence(for request: URLRequest) async throws {
        guard let host = request.url?.host(), lock.withLock({ _silentHosts.contains(host) }) else { return }
        try await Task.sleep(for: .seconds(60))
    }

    /// Follows redirects the way URLSession does for a feed: each one is
    /// put to the same `FeedRedirects` its delegate asks, and a body past
    /// the limit fails the same way.
    func sendNotingMove(_ request: URLRequest, upTo limit: Int, following allowed: @escaping @Sendable (_ from: URL, _ to: URL) async throws -> Bool) async throws -> (data: Data, response: HTTPURLResponse, movedTo: URL?) {
        var current = request
        var redirects = FeedRedirects(allowed: allowed)
        for _ in 0..<10 {
            let (data, response) = try await send(current)
            guard (300..<400).contains(response.statusCode), response.statusCode != 304,
                  let location = response.value(forHTTPHeaderField: "Location"),
                  let named = URL(string: location, relativeTo: current.url)?.absoluteURL else {
                guard data.count <= limit else { throw ConnectorError.bodyOver(limit) }
                return (data, response, redirects.movedTo)
            }
            var proposed = current
            proposed.url = named
            guard let next = try await redirects.next(after: response, proposed: proposed) else {
                throw HTTPRedirects.refused(response.statusCode)
            }
            current = next
        }
        throw ConnectorError.badResponse("too many redirects")
    }

    /// Follows the redirects `allowed` accepts with the request's headers,
    /// as URLSession does, and returns the first it refuses.
    func send(_ request: URLRequest, followingRedirectsOnlyTo allowed: @escaping @Sendable (URL) -> Bool) async throws -> (Data, HTTPURLResponse) {
        var current = request
        for _ in 0..<10 {
            let (data, response) = try await send(current)
            guard (300..<400).contains(response.statusCode), response.statusCode != 304,
                  let location = response.value(forHTTPHeaderField: "Location"),
                  let next = URL(string: location, relativeTo: current.url)?.absoluteURL, allowed(next) else {
                return (data, response)
            }
            current.url = next
        }
        throw ConnectorError.badResponse("too many redirects")
    }

    /// Sends once and, as URLSession does with its redirects refused, turns
    /// a 3xx answer other than 304 into `.badResponse`.
    func sendRefusingRedirects(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await send(request)
        try HTTPRedirects.refuse(response)
        return (data, response)
    }
}
