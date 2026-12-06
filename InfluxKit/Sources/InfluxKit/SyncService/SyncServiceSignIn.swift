import Foundation

/// What one Sign in with Apple request returned.
public struct AppleIDResult: Sendable, Hashable {
    /// The identity token: a JWT whose `nonce` claim is the hash the
    /// request was given.
    public var identityToken: String
    /// The authorization code of the same result. Apple takes it once,
    /// within five minutes.
    public var authorizationCode: String

    public init(identityToken: String, authorizationCode: String) {
        self.identityToken = identityToken
        self.authorizationCode = authorizationCode
    }
}

/// Why a Sign in with Apple request returned nothing.
public enum AppleSignInFailure: Error, Sendable, Hashable {
    /// The reader closed the sheet.
    case cancelled
    /// Anything else: no Apple Account on the device, no network, the
    /// system refused, or a result without a token.
    case failed
}

/// Sign in with Apple, as the app shows it: the system's sheet in the
/// app, and a stand-in in tests.
public protocol AppleIDSignIn: Sendable {
    /// Asks Apple for a sign-in with `nonce` as the request's nonce, and
    /// for no name and no email: the server uses only the Apple Account's
    /// stable ID.
    func signIn(nonce: String) async throws(AppleSignInFailure) -> AppleIDResult
}

/// Why signing in to Influx Sync, or deleting the reader there, didn't.
public enum SyncServiceSignInError: Error, Sendable, Hashable {
    /// The reader closed the Sign in with Apple sheet. Nothing was sent.
    case cancelled
    /// Sign in with Apple failed for another reason. Nothing was sent.
    case appleFailed
    /// The server's answer, or no answer.
    case server(SyncServiceError)
    /// The server gave a session but this device couldn't keep it.
    case notKept
}

/// Signing this device in to Influx Sync and out again, deleting the
/// reader there, and the switch that reads feeds through it, as the
/// contract fixes them (`docs/sync-contract.md`, "The reader session").
///
/// Every Sign in with Apple request has a new nonce
/// (`SyncServiceNonce`): Apple is given its hash and the server the nonce
/// itself. Each identity token signs in once, so a sign-in the server put
/// off (429, 503) starts again with a new request to Apple.
public struct SyncServiceSignIn: Sendable {
    public let client: SyncServiceClient
    public let sessions: SyncServiceSessionStore
    public let store: InfluxStore
    public let apple: any AppleIDSignIn
    private let makeNonce: @Sendable () -> SyncServiceNonce

    /// `makeNonce` is for tests.
    public init(client: SyncServiceClient, sessions: SyncServiceSessionStore, store: InfluxStore, apple: any AppleIDSignIn,
                makeNonce: @escaping @Sendable () -> SyncServiceNonce = { .random() }) {
        self.client = client
        self.sessions = sessions
        self.store = store
        self.apple = apple
        self.makeNonce = makeNonce
    }

    /// Asks Apple, then the server (`POST /v1/session`), and keeps the
    /// session it gives in this device's keychain, replacing any other.
    @discardableResult
    public func signIn() async throws(SyncServiceSignInError) -> SyncServiceSession {
        let nonce = makeNonce()
        let result = try await askApple(nonce)
        let answer: SessionResponse
        do throws(SyncServiceError) {
            answer = try await client.signIn(identityToken: result.identityToken, nonce: nonce)
        } catch {
            throw .server(error)
        }
        let session = SyncServiceSession(token: answer.session, readerID: answer.reader.id)
        do {
            try await sessions.keep(session)
        } catch {
            throw .notKept
        }
        return session
    }

    /// Signs this device out (`DELETE /v1/session`) and forgets its
    /// session, whatever the server answers: a session the server never
    /// heard the end of ends there after 180 days unused. The switch, a
    /// setting of every device, stays as it is. Returns whether the
    /// server confirmed.
    @discardableResult
    public func signOut() async -> Bool {
        guard await sessions.session() != nil else { return true }
        var confirmed = true
        do throws(SyncServiceError) {
            try await client.signOut()
        } catch .signedOut {
            // The server had already forgotten it.
        } catch {
            confirmed = false
        }
        try? await sessions.forget()
        return confirmed
    }

    /// Asks Apple once more, then has the server delete the reader with
    /// that result (`DELETE /v1/reader`), sent straight away, so the server
    /// can end the app's authorization at Apple too. Then forgets this
    /// device's session and turns the switch off. When the reader closes
    /// the Apple sheet this throws `.cancelled` and deletes nothing; when
    /// Apple fails otherwise, `.appleFailed`, and the caller may offer
    /// `deleteReaderWithoutApple()`.
    public func deleteReader() async throws(SyncServiceSignInError) {
        guard await sessions.session() != nil else { throw .server(.signedOut) }
        let nonce = makeNonce()
        let result = try await askApple(nonce)
        try await delete(ReaderDeletion(identityToken: result.identityToken, nonce: nonce.value,
                                        authorizationCode: result.authorizationCode))
    }

    /// Has the server delete the reader without a new Apple result. The
    /// app's authorization at Apple then stays until the person ends it in
    /// their Apple Account's settings.
    public func deleteReaderWithoutApple() async throws(SyncServiceSignInError) {
        try await delete(nil)
    }

    private func delete(_ deletion: ReaderDeletion?) async throws(SyncServiceSignInError) {
        do throws(SyncServiceError) {
            try await client.deleteReader(deletion)
        } catch {
            throw .server(error)
        }
        // The reader is gone on the server, so every device's session is.
        try? await sessions.forget()
        try? await store.setSyncServiceFeeds(on: false)
    }

    /// Turns the switch on or off for every device. It goes on only while
    /// this device holds a session (`SyncServiceError.signedOut`
    /// otherwise), so a reader can't put their feeds on a server none of
    /// their devices can read; it goes off whatever.
    public func setFeeds(on: Bool) async throws {
        if on, await sessions.session() == nil { throw SyncServiceError.signedOut }
        try await store.setSyncServiceFeeds(on: on)
    }

    private func askApple(_ nonce: SyncServiceNonce) async throws(SyncServiceSignInError) -> AppleIDResult {
        let result: AppleIDResult
        do throws(AppleSignInFailure) {
            result = try await apple.signIn(nonce: nonce.hashed)
        } catch .cancelled {
            throw .cancelled
        } catch {
            throw .appleFailed
        }
        guard !result.identityToken.isEmpty else { throw .appleFailed }
        return result
    }
}
