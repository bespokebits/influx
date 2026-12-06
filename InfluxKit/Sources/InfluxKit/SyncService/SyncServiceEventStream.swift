import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Influx Sync's change stream (`GET /v1/events`), held while the app is on
/// screen, the way a Sammy account holds its own (ADR 0038). An event
/// carries no article and no place. Each `feed.changed` starts a read of
/// the server's list after the cursor (`SyncServiceFeeds.read`), which
/// brings whatever changed, in every feed; each `place.changed` starts a
/// pass over the reader's places (`SyncServicePlaces.sync`); `ready`, sent
/// once a connection is subscribed, starts both. A hint that arrives during
/// a read gets one more read of its kind after it, however many arrive. The
/// server doesn't replay, so every connection's `ready` reads. Comments
/// (keepalives), unknown events and unknown members of an event's data are
/// ignored.
///
/// After a connection ends it connects again, after the server's `retry`,
/// or a back-off of a second doubling to two minutes, jittered, when that
/// is longer (`SammyFeedEvents.reconnectDelay`); a connection that reached
/// `ready` starts the back-off over. A connection silent for
/// `SyncServiceClient.idleTimeout` has died and is dropped. It stops for
/// good when the server refuses the session (401, which the session's
/// provider is told), offers no stream (403, 404, 410, or a 200 that isn't
/// an event stream), or the task running it is cancelled.
public actor SyncServiceEventStream {
    /// Why `run` ended.
    public enum Ending: Sendable, Hashable {
        /// No session, or the server refused it.
        case signedOut
        /// The server offers no stream: read on the poll alone.
        case unavailable
        /// The task was cancelled.
        case cancelled
    }

    /// What an event calls for.
    enum Read: Hashable, CaseIterable {
        case feeds
        case places
    }

    private enum Close {
        case ended(ready: Bool, retryAfter: TimeInterval?)
        case signedOut
        case unavailable
    }

    private let client: SyncServiceClient
    private let transport: any EventStreamTransport
    private let read: @Sendable () async -> Void
    private let readPlaces: @Sendable () async -> Void
    private let live: @Sendable (Bool) async -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    private let jitter: @Sendable () -> Double
    private let now: @Sendable () -> Date

    private var retry: TimeInterval?
    private var readers: [Read: Task<Void, Never>] = [:]
    private var again: Set<Read> = []

    /// `read` reads the server's list (`SyncServiceFeeds.read`) and
    /// `readPlaces` the reader's places (`SyncServicePlaces.sync`); `live`
    /// says whether the stream is subscribed, for the poll cadence.
    /// `sleep`, `jitter` and `now` are for tests.
    public init(client: SyncServiceClient, transport: any EventStreamTransport,
                read: @escaping @Sendable () async -> Void,
                readPlaces: @escaping @Sendable () async -> Void = {},
                live: @escaping @Sendable (Bool) async -> Void = { _ in },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                jitter: @escaping @Sendable () -> Double = { Double.random(in: 0.9...1.1) },
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client
        self.transport = transport
        self.read = read
        self.readPlaces = readPlaces
        self.live = live
        self.sleep = sleep
        self.jitter = jitter
        self.now = now
    }

    /// A stream whose events read `feeds`, and `places` when given.
    public init(feeds: SyncServiceFeeds, places: SyncServicePlaces? = nil, transport: any EventStreamTransport,
                live: @escaping @Sendable (Bool) async -> Void = { _ in }) {
        self.init(client: feeds.client, transport: transport, read: { _ = try? await feeds.read() },
                  readPlaces: { try? await places?.sync() }, live: live)
    }

    /// Runs until the session is refused, the server offers no stream, or
    /// the task is cancelled.
    public func run() async -> Ending {
        defer { readers.values.forEach { $0.cancel() } }
        var attempt = 0
        while !Task.isCancelled {
            var retryAfter: TimeInterval?
            switch await connect() {
            case .signedOut: return .signedOut
            case .unavailable: return .unavailable
            case .ended(let ready, let after):
                if ready { attempt = 0 }
                retryAfter = after
            }
            if Task.isCancelled { break }
            let delay = SammyFeedEvents.reconnectDelay(attempt: attempt, jitter: jitter(), retry: retry, retryAfter: retryAfter)
            do {
                try await sleep(.seconds(delay))
            } catch {
                break
            }
            attempt += 1
        }
        return .cancelled
    }

    private func connect() async -> Close {
        guard let (request, session) = await client.eventsRequest() else { return .signedOut }
        var parser = ServerSentEventParser()
        var opened = false
        var ready = false
        do {
            for try await chunk in transport.open(request) {
                switch chunk {
                case .response(let response):
                    guard !opened else { continue }
                    opened = true
                    if let close = await check(response, request: request, session: session) { return close }
                case .bytes(let bytes):
                    guard opened else { return .ended(ready: false, retryAfter: nil) }
                    for event in try parser.push(bytes) {
                        let reads = handle(event)
                        guard !reads.isEmpty else { continue }
                        if !ready { await live(true) }
                        ready = true
                        reads.forEach(scheduleRead)
                    }
                }
            }
        } catch {
            // A dropped connection, or a body that isn't an event stream.
        }
        if ready { await live(false) }
        return .ended(ready: ready, retryAfter: nil)
    }

    /// What a response's status says, or nil for a stream to read.
    private func check(_ response: HTTPURLResponse, request: URLRequest, session: SyncServiceSession) async -> Close? {
        guard client.isFromServer(response, for: request) else { return .unavailable }
        switch response.statusCode {
        case 200:
            let type = response.value(forHTTPHeaderField: "Content-Type")?.split(separator: ";").first
            guard type?.trimmingCharacters(in: .whitespaces).lowercased() == "text/event-stream" else { return .unavailable }
            return nil
        case 401:
            await client.sessions.refused(session)
            return .signedOut
        case 403, 404, 410:
            return .unavailable
        case 429, 503:
            let at = now()
            return .ended(ready: false, retryAfter: ConnectorError.retryAfter(response, now: at).map { max(0, $0.timeIntervalSince(at)) })
        default:
            return .ended(ready: false, retryAfter: nil)
        }
    }

    /// Takes in one thing the stream said; what it calls for.
    private func handle(_ event: ServerSentEvent) -> Set<Read> {
        switch event {
        case .retry(let milliseconds):
            retry = TimeInterval(milliseconds) / 1000
            return []
        case .comment:
            return []
        case .event(let name, let data):
            return Self.reads(name: name, data: data)
        }
    }

    /// What the event `name` with `data` calls for: both reads for `ready`,
    /// the feeds for a `feed.changed` that names a feed, the places for a
    /// `place.changed`. Anything else is ignored.
    static func reads(name: String, data: String) -> Set<Read> {
        switch name {
        case SyncServiceEvent.ready:
            return [.feeds, .places]
        case SyncServiceEvent.feedChanged:
            guard let changed = try? SyncServiceCoding.decoder().decode(SyncServiceEvent.FeedChanged.self, from: Data(data.utf8)) else {
                return []
            }
            return changed.feed.isEmpty ? [] : [.feeds]
        case SyncServiceEvent.placeChanged:
            return [.places]
        default:
            return []
        }
    }

    /// Reads soon: at once, or once more after the read of that kind
    /// under way.
    private func scheduleRead(_ kind: Read) {
        guard readers[kind] == nil else {
            again.insert(kind)
            return
        }
        readers[kind] = Task { await self.readLoop(kind) }
    }

    private func readLoop(_ kind: Read) async {
        repeat {
            again.remove(kind)
            switch kind {
            case .feeds: await read()
            case .places: await readPlaces()
            }
        } while again.contains(kind) && !Task.isCancelled
        readers[kind] = nil
    }
}
