import Foundation

/// This device's session with Influx Sync, kept where the app puts it: a
/// keychain service that never syncs, so the session stays on this device,
/// out of iCloud Keychain and out of CloudKit. Each device signs in to the
/// server for itself (`docs/sync-contract.md`, "The reader session").
///
/// One session per server: the item is named by the server's origin, so a
/// build pointed at another server finds none. The store reads the
/// keychain once and keeps what it found; a read that fails is not kept,
/// and counts as no session until it succeeds.
///
/// Nothing here writes a token anywhere but `credentials`: not to a log,
/// an error or a diagnostic.
public actor SyncServiceSessionStore: SyncServiceSessionProvider {
    /// The server's origin, which names the item.
    public nonisolated let server: URL
    private let credentials: any CredentialStore
    /// What the keychain holds, once read: `.some(nil)` for no session.
    private var cached: SyncServiceSession??
    private var watchers: [UUID: AsyncStream<Bool>.Continuation] = [:]

    public init(server: URL, credentials: any CredentialStore) {
        self.server = server
        self.credentials = credentials
    }

    /// The keychain item's account: the server's origin, lower case.
    public static func account(for server: URL) -> String {
        let origin = ServerAddress.origin(from: server.absoluteString)?.absoluteString ?? server.absoluteString.lowercased()
        return "session \(origin)"
    }

    private var account: String { Self.account(for: server) }

    /// The item as stored: the token and the reader it belongs to.
    private struct Stored: Codable {
        var token: String
        var readerID: String
    }

    // MARK: SyncServiceSessionProvider

    public func session() async -> SyncServiceSession? {
        if let cached { return cached }
        let stored: Stored?
        do {
            stored = try credentials.load(Stored.self, for: account)
        } catch {
            return nil
        }
        let session = stored.map { SyncServiceSession(token: $0.token, readerID: $0.readerID) }
        cached = .some(session)
        return session
    }

    /// Forgets `session` when it is still the one kept: one stored since,
    /// by signing in again, is left alone.
    public func refused(_ session: SyncServiceSession) async {
        guard await self.session() == session else { return }
        try? forget()
    }

    // MARK: Keeping

    /// Keeps `session` as this device's, replacing any other.
    public func keep(_ session: SyncServiceSession) throws {
        try credentials.save(Stored(token: session.token, readerID: session.readerID), for: account)
        cached = .some(session)
        tell(true)
    }

    /// Forgets this device's session. The keychain item goes even when the
    /// store had no copy of it read yet. When the keychain refuses, the
    /// session is still forgotten for as long as the app runs.
    public func forget() throws {
        defer {
            cached = .some(nil)
            tell(false)
        }
        try credentials.delete(for: account)
    }

    // MARK: Watching

    /// Whether this device holds a session: now, then after each change,
    /// until the caller stops reading.
    public func signedIn() async -> AsyncStream<Bool> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.yield(await session() != nil)
        watchers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.stopWatching(id) }
        }
        return stream
    }

    private func stopWatching(_ id: UUID) {
        watchers[id] = nil
    }

    private func tell(_ signedIn: Bool) {
        for watcher in watchers.values { watcher.yield(signedIn) }
    }
}
