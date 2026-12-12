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
/// Only the separate invitation goes to iCloud Keychain. Neither the
/// invitation nor the session goes to a log, an error or a diagnostic.
public actor SyncServiceSessionStore: SyncServiceSessionProvider {
    /// The server's origin, which names the item.
    public nonisolated let server: URL
    private let credentials: any CredentialStore
    private let invitations: (any CredentialStore)?
    private var attempting = false
    private var retryAfter: Date?
    private var optedOut = false
    private var revision: UInt64 = 0
    /// What the keychain holds, once read: `.some(nil)` for no session.
    private var cached: SyncServiceSession??
    private var watchers: [UUID: AsyncStream<Bool>.Continuation] = [:]

    public init(server: URL, credentials: any CredentialStore, invitations: (any CredentialStore)? = nil) {
        self.invitations = invitations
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
        var token: String?
        var readerID: String?
        // Absent in existing installations. A direct session shares once.
        var published: String?
        var joined: Bool?
        var signedOut: Bool?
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
        optedOut = stored?.signedOut == true
        let session: SyncServiceSession?
        if let token = stored?.token, let readerID = stored?.readerID, !optedOut {
            session = SyncServiceSession(token: token, readerID: readerID)
        } else {
            session = nil
        }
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
        try keep(session, joined: false)
    }

    private func keep(_ session: SyncServiceSession, joined: Bool) throws {
        try credentials.save(Stored(token: session.token, readerID: session.readerID, joined: joined), for: account)
        revision &+= 1
        optedOut = false
        cached = .some(session)
        tell(true)
    }

    /// Forget the bearer and, when automatic sign-in is available, record
    /// the sign-out. If Keychain refuses the write, stay out for this run.
    public func forget() throws {
        defer {
            cached = .some(nil)
            tell(false)
        }
        revision &+= 1
        optedOut = true
        guard let invitations else { return try credentials.delete(for: account) }
        // Replace the local session atomically. A missing item means a
        // new device, so deleting it would sign the reader straight back in.
        let published = try? credentials.load(Stored.self, for: account)?.published
        try credentials.save(Stored(signedOut: true), for: account)
        if let published, published.hasPrefix(prefix) { try? invitations.delete(for: published) }
    }

    // MARK: Automatic sign-in

    private var prefix: String { "invite " + account + " " }

    /// Returns true while waiting for Keychain or a temporary failure.
    /// The caller cancels when the app leaves the screen or the switch
    /// goes off. Manual sign-in and sign-out always take precedence.
    public func syncSignIn(client: SyncServiceClient, store: InfluxStore,
                           authorized: @Sendable (String) async -> Bool) async -> Bool {
        guard let invitations, client.server == server else { return false }
        guard !attempting else { return true }
        if let retryAfter, retryAfter > client.now() { return true }
        attempting = true
        defer { attempting = false }
        let version = revision
        do {
            guard try await store.isSyncServiceFeedsOn(), !Task.isCancelled else { return false }
            let current = await session()
            guard cached != nil else { return true } // A locked keychain is not a new device.
            guard !optedOut, version == revision, !Task.isCancelled else { return false }
            if let current {
                guard var local = try credentials.load(Stored.self, for: account),
                      local.token == current.token, local.joined != true, local.published == nil else { return false }
                let invitation = try await client.invitation(for: current)
                guard await authorized(invitation.user) else { return true }
                guard try await store.isSyncServiceFeedsOn(), !Task.isCancelled, version == revision else { return false }
                // One item per issuer. Two devices upgrading together must
                // never overwrite or revoke each other's invitations.
                let name = prefix + SyncServiceNonce.hash(invitation.grant)
                try invitations.save(invitation, for: name)
                local.published = name
                try credentials.save(local, for: account)
                return false
            }

            for name in try invitations.accounts().filter({ $0.hasPrefix(prefix) }).sorted() {
                guard let invitation = try invitations.load(KeychainInvitation.self, for: name),
                      name == prefix + SyncServiceNonce.hash(invitation.grant),
                      await authorized(invitation.user) else { continue }
                guard !Task.isCancelled, version == revision else { return false }
                let answer: SessionResponse
                do {
                    answer = try await client.join(invitation)
                } catch SyncServiceError.signedOut {
                    // Only the issuer of this exact invitation was refused.
                    try? invitations.delete(for: name)
                    continue
                }
                do {
                    guard try await store.isSyncServiceFeedsOn(), !Task.isCancelled, version == revision else {
                        await client.discard(answer)
                        return false
                    }
                    try keep(SyncServiceSession(token: answer.session, readerID: answer.reader.id), joined: true)
                    return false
                } catch {
                    await client.discard(answer)
                    throw error
                }
            }
            return true
        } catch SyncServiceError.retryLater(let until) {
            retryAfter = until
            return true
        } catch {
            return true
        }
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
