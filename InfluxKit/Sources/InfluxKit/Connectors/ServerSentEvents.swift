import Foundation
import ServerSentEvents
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One thing a server-sent event stream (`text/event-stream`) says, as
/// the HTML standard's parsing rules read it.
public enum ServerSentEvent: Sendable, Hashable {
    /// An event: its `event:` name ("message" when it named none) and its
    /// `data:` lines joined by line feeds.
    case event(name: String, data: String)
    /// A `retry:` field: how long to wait before connecting again.
    case retry(milliseconds: Int)
    /// A comment line (`: keepalive`), without its colon and one space.
    case comment(String)
}

/// Reads a `text/event-stream` body as its bytes arrive, in chunks of any
/// size: lines end with CRLF, LF or CR, even when a chunk ends between a
/// CR and its LF; a leading byte order mark is dropped; an event is sent
/// at the blank line that ends it, and one cut off by the end of the
/// stream is not. `id:` fields and unknown fields are ignored.
public struct ServerSentEventParser: Sendable {
    /// The longest line, or event, read before the stream is given up as
    /// not what it says it is. The change stream's are a few dozen bytes.
    public static let maxBytes = ServerSentEvents.ServerSentEventParser.maxBytes

    /// A line or an event longer than `maxBytes`.
    public struct TooLong: Error, Sendable, Hashable {}

    // This transport counts the last data line's trailing LF against its budget.
    private var parser = ServerSentEvents.ServerSentEventParser(maxFrameBytes: Self.maxBytes - 1)

    public init() {}

    public mutating func push(_ bytes: some Sequence<UInt8>) throws(TooLong) -> [ServerSentEvent] {
        do {
            return try parser.push(bytes).map {
                switch $0 {
                case let .event(name, data): .event(name: name, data: data)
                case let .comment(text): .comment(text)
                case let .retry(delay): .retry(milliseconds: delay)
                }
            }
        } catch { throw TooLong() }
    }
}

/// What an event stream's connection sends up.
public enum EventStreamChunk: Sendable {
    /// The response's status and headers, first and once.
    case response(HTTPURLResponse)
    /// The next bytes of the body, as they arrive.
    case bytes(Data)
}

/// Opens a long-lived HTTP response and hands up its body as it arrives.
/// The app's uses `URLSession`, whose streaming delegate Linux Foundation
/// may lack, so InfluxKit only knows this.
public protocol EventStreamTransport: Sendable {
    /// Sends `request` as it is, following no redirect, and ends a
    /// connection that sends nothing for the request's `timeoutInterval`.
    /// The stream yields `.response` first, then the body's bytes; it
    /// finishes when the server ends the body and throws when the
    /// connection fails. Ending iteration closes the connection.
    func open(_ request: URLRequest) -> AsyncThrowingStream<EventStreamChunk, any Error>
}
