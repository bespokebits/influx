import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import InfluxKit

// Signing a device in to Influx Sync and out again, deleting the reader,
// and the switch, against a stub server that keeps the contract
// (docs/sync-contract.md, "The reader session").

/// Sign in with Apple in a test: it answers with a token that names the
/// nonce hash it was given, or fails as told, and records each request.
final class FakeAppleSignIn: AppleIDSignIn, @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [AppleSignInFailure?]
    private var _nonces: [String] = []

    /// Each request takes the next outcome, nil for a result; the last
    /// one repeats.
    init(_ outcomes: [AppleSignInFailure?] = [nil]) {
        self.outcomes = outcomes
    }

    var nonces: [String] { lock.withLock { _nonces } }

    func signIn(nonce: String) async throws(AppleSignInFailure) -> AppleIDResult {
        let failure: AppleSignInFailure? = lock.withLock {
            _nonces.append(nonce)
            return outcomes.count > 1 ? outcomes.removeFirst() : outcomes.first ?? nil
        }
        if let failure { throw failure }
        return AppleIDResult(identityToken: Self.token(for: nonce), authorizationCode: "code-\(nonce.prefix(8))")
    }

    /// The identity token Apple gives for `nonce`: its claim is the nonce.
    static func token(for nonce: String) -> String { "header.\(nonce).signature" }
}

/// A server that keeps the reader session part of the contract: it checks
/// the nonce against the token's claim as the server does, hands out
/// sessions, forgets them, and deletes the reader.
final class FakeSessionServer: @unchecked Sendable {
    static let origin = URL(string: "https://sync.example.com")!
    private let lock = NSLock()
    private var sessions: [String: String] = [:]
    private var issued = 0
    private var _requests: [URLRequest] = []
    private var _deleted = 0
    /// A status every request answers with instead, and its headers.
    private var override: FakeHTTPClient.Response?
    private var offline = false

    var requests: [URLRequest] { lock.withLock { _requests } }
    var deleted: Int { lock.withLock { _deleted } }
    var live: Int { lock.withLock { sessions.count } }
    func answer(_ response: FakeHTTPClient.Response?) { lock.withLock { override = response } }
    func goOffline(_ value: Bool = true) { lock.withLock { offline = value } }

    var http: FakeHTTPClient {
        FakeHTTPClient { [self] request in try respond(request) }
    }

    private func respond(_ request: URLRequest) throws -> FakeHTTPClient.Response {
        try lock.withLock {
            _requests.append(request)
            if offline { throw ConnectorError.offline }
            if let override { return override }
            let bearer = request.value(forHTTPHeaderField: "Authorization")?.dropFirst("Bearer ".count).description
            let path = request.url?.path ?? ""
            switch (request.httpMethod ?? "GET", path) {
            case ("POST", SyncServiceContract.Path.session):
                guard request.value(forHTTPHeaderField: "Authorization") == nil else { return .init(status: 400, text: #"{"error":"bad_request"}"#) }
                let body = try SyncServiceCoding.decoder().decode(SessionRequest.self, from: request.httpBody ?? Data())
                guard SyncServiceContract.nonceLength.contains(body.nonce.utf8.count) else {
                    return .init(status: 400, text: #"{"error":"bad_request"}"#)
                }
                // The token's claim is the hash of the nonce sent.
                guard body.identityToken == FakeAppleSignIn.token(for: SyncServiceNonce.hash(body.nonce)) else {
                    return .init(status: 401, text: #"{"error":"unauthorized"}"#)
                }
                issued += 1
                let token = "session-\(issued)"
                sessions[token] = "reader-0001"
                let answer = SessionResponse(session: token, reader: SyncReader(id: "reader-0001"))
                return .init(status: 200, headers: ["Content-Type": "application/json"], body: try SyncServiceCoding.encoder().encode(answer))
            case ("DELETE", SyncServiceContract.Path.session):
                guard let bearer, sessions.removeValue(forKey: bearer) != nil else { return .init(status: 401, text: #"{"error":"unauthorized"}"#) }
                return .init(status: 204)
            case ("DELETE", SyncServiceContract.Path.reader):
                guard let bearer, sessions[bearer] != nil else { return .init(status: 401, text: #"{"error":"unauthorized"}"#) }
                if let body = request.httpBody, !body.isEmpty {
                    let deletion = try SyncServiceCoding.decoder().decode(ReaderDeletion.self, from: body)
                    guard deletion.identityToken == FakeAppleSignIn.token(for: SyncServiceNonce.hash(deletion.nonce)) else {
                        return .init(status: 401, text: #"{"error":"unauthorized"}"#)
                    }
                }
                sessions.removeAll()
                _deleted += 1
                return .init(status: 204)
            default:
                return .init(status: 404, text: #"{"error":"not_found"}"#)
            }
        }
    }
}

private enum SignInRig {
    static let t0 = Date(timeIntervalSince1970: 1_793_000_000)
    static let nonce = SyncServiceNonce(value: "nonce-0123456789")

    struct Parts {
        let server: FakeSessionServer
        let apple: FakeAppleSignIn
        let credentials: InMemoryCredentialStore
        let sessions: SyncServiceSessionStore
        let store: InfluxStore
        let signIn: SyncServiceSignIn
    }

    static func make(apple: FakeAppleSignIn = FakeAppleSignIn(), credentials: InMemoryCredentialStore = InMemoryCredentialStore(),
                     nonce: SyncServiceNonce? = nil) throws -> Parts {
        let server = FakeSessionServer()
        let sessions = SyncServiceSessionStore(server: FakeSessionServer.origin, credentials: credentials)
        let client = SyncServiceClient(server: FakeSessionServer.origin, sessions: sessions, http: server.http, now: { t0 })
        let store = try InfluxStore.inMemory()
        let signIn = SyncServiceSignIn(client: client, sessions: sessions, store: store, apple: apple,
                                       makeNonce: { nonce ?? .random() })
        return Parts(server: server, apple: apple, credentials: credentials, sessions: sessions, store: store, signIn: signIn)
    }
}

// MARK: - The nonce

@Suite struct SyncServiceNonceRule {
    @Test func theHashIsTheContractsExample() {
        #expect(SyncServiceNonce.hash("nonce-0123456789") == "bbaa7c64cea7af5c30f5a60798e7c7bf19980712e2f60fb710f292ecc9b34221")
        #expect(SignInRig.nonce.hashed == "bbaa7c64cea7af5c30f5a60798e7c7bf19980712e2f60fb710f292ecc9b34221")
    }

    @Test func theHashIsSHA256OfTheUTF8BytesInLowercaseHex() {
        for text in ["", "abc", "naïve ☕︎ nonce", String(repeating: "x", count: 256)] {
            #expect(SyncServiceNonce.hash(text) == TestSHA256.hex(Data(text.utf8)))
        }
    }

    @Test func aNewNonceIsThirtyTwoRandomBytesAsBase64URLText() throws {
        let first = SyncServiceNonce.random(), second = SyncServiceNonce.random()
        #expect(first != second)
        #expect(first.value.count == 43)
        #expect(SyncServiceContract.nonceLength.contains(first.value.utf8.count))
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        #expect(first.value.allSatisfy(allowed.contains))
    }

    @Test func aNewNonceTakesItsBytesFromTheGenerator() {
        struct Counting: RandomNumberGenerator {
            var count: UInt64 = 0
            mutating func next() -> UInt64 {
                count += 1
                return count
            }
        }
        var a = Counting(), b = Counting()
        #expect(SyncServiceNonce.random(using: &a) == SyncServiceNonce.random(using: &b))
    }
}

// MARK: - The session store

@Suite struct SyncServiceSessionKeeping {
    static let one = SyncServiceSession(token: "session-1", readerID: "reader-0001")
    static let two = SyncServiceSession(token: "session-2", readerID: "reader-0001")

    @Test func aSessionIsKeptUnderTheServersOriginAndReadBack() async throws {
        let credentials = InMemoryCredentialStore()
        let store = SyncServiceSessionStore(server: URL(string: "https://Sync.Example.com/")!, credentials: credentials)
        #expect(await store.session() == nil)
        try await store.keep(Self.one)
        #expect(try credentials.accounts() == ["session https://sync.example.com"])
        // A new store, as at the next launch, reads it from the keychain.
        let again = SyncServiceSessionStore(server: URL(string: "https://sync.example.com")!, credentials: credentials)
        #expect(await again.session() == Self.one)
    }

    @Test func anotherServerFindsNoSession() async throws {
        let credentials = InMemoryCredentialStore()
        try await SyncServiceSessionStore(server: URL(string: "https://sync.example.com")!, credentials: credentials).keep(Self.one)
        let other = SyncServiceSessionStore(server: URL(string: "https://other.example.com")!, credentials: credentials)
        #expect(await other.session() == nil)
    }

    @Test func aRefusalForgetsOnlyTheSessionStillKept() async throws {
        let credentials = InMemoryCredentialStore()
        let store = SyncServiceSessionStore(server: FakeSessionServer.origin, credentials: credentials)
        try await store.keep(Self.two)
        await store.refused(Self.one)
        #expect(await store.session() == Self.two)
        await store.refused(Self.two)
        #expect(await store.session() == nil)
        #expect(try credentials.accounts().isEmpty)
    }

    @Test func watchersHearEachChange() async throws {
        let store = SyncServiceSessionStore(server: FakeSessionServer.origin, credentials: InMemoryCredentialStore())
        var changes = await store.signedIn().makeAsyncIterator()
        #expect(await changes.next() == false)
        try await store.keep(Self.one)
        #expect(await changes.next() == true)
        try await store.forget()
        #expect(await changes.next() == false)
    }

    /// A keychain that can't be read now (an iPhone before its first
    /// unlock) counts as no session, and is asked again next time.
    @Test func aFailedReadIsNotKept() async throws {
        final class Locked: CredentialStore, @unchecked Sendable {
            let inner = InMemoryCredentialStore()
            var locked = true
            func data(for account: String) throws -> Data? {
                if locked { throw KeychainLocked() }
                return try inner.data(for: account)
            }
            func setData(_ data: Data, for account: String) throws { try inner.setData(data, for: account) }
            func deleteData(for account: String) throws { try inner.deleteData(for: account) }
            func accounts() throws -> [String] { try inner.accounts() }
            struct KeychainLocked: Error {}
        }
        let keychain = Locked()
        try keychain.inner.save(["token": "session-1", "readerID": "reader-0001"], for: SyncServiceSessionStore.account(for: FakeSessionServer.origin))
        let store = SyncServiceSessionStore(server: FakeSessionServer.origin, credentials: keychain)
        #expect(await store.session() == nil)
        keychain.locked = false
        #expect(await store.session() == Self.one)
    }
}

// MARK: - Signing in

@Suite struct SyncServiceSigningIn {
    @Test func signingInGivesAppleTheHashAndTheServerTheNonce() async throws {
        let rig = try SignInRig.make(nonce: SignInRig.nonce)
        let session = try await rig.signIn.signIn()
        #expect(session == SyncServiceSession(token: "session-1", readerID: "reader-0001"))
        #expect(rig.apple.nonces == [SignInRig.nonce.hashed])
        let request = try #require(rig.server.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://sync.example.com/v1/session")
        // No session goes with a sign-in.
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let sent = try SyncServiceCoding.decoder().decode(SessionRequest.self, from: request.httpBody ?? Data())
        #expect(sent == SessionRequest(identityToken: FakeAppleSignIn.token(for: SignInRig.nonce.hashed), nonce: "nonce-0123456789"))
        // Kept in the keychain, and read by the requests that follow.
        #expect(await rig.sessions.session() == session)
        #expect(try rig.credentials.accounts() == ["session https://sync.example.com"])
    }

    @Test func theRequestBodyIsTheContractsSessionRequest() async throws {
        let rig = try SignInRig.make()
        _ = try? await rig.signIn.client.signIn(identityToken: "header.payload.signature", nonce: SignInRig.nonce)
        let body = try #require(rig.server.requests.first?.httpBody)
        let fixture = try SyncServiceClientRequests.fixture("session-request.json")
        #expect(try SyncServiceCoding.decoder().decode(SessionRequest.self, from: body)
            == SyncServiceCoding.decoder().decode(SessionRequest.self, from: fixture))
    }

    @Test func eachSignInHasANewNonce() async throws {
        let rig = try SignInRig.make()
        try await rig.signIn.signIn()
        try await rig.signIn.signIn()
        #expect(Set(rig.apple.nonces).count == 2)
        #expect(await rig.sessions.session()?.token == "session-2")
    }

    @Test func closingTheAppleSheetSendsNothing() async throws {
        let rig = try SignInRig.make(apple: FakeAppleSignIn([.cancelled]))
        await #expect(throws: SyncServiceSignInError.cancelled) { try await rig.signIn.signIn() }
        #expect(rig.server.requests.isEmpty)
        #expect(await rig.sessions.session() == nil)
    }

    @Test func anAppleFailureSendsNothing() async throws {
        let rig = try SignInRig.make(apple: FakeAppleSignIn([.failed]))
        await #expect(throws: SyncServiceSignInError.appleFailed) { try await rig.signIn.signIn() }
        #expect(rig.server.requests.isEmpty)
    }

    /// The server can't read Apple's keys: try again later, with a new
    /// sign-in, since each token signs in once.
    @Test func unavailableSaysWhenToTryAgain() async throws {
        let rig = try SignInRig.make()
        rig.server.answer(.init(status: 503, headers: ["Retry-After": "30"], text: #"{"error":"unavailable"}"#))
        await #expect(throws: SyncServiceSignInError.server(.retryLater(SignInRig.t0.addingTimeInterval(30)))) {
            try await rig.signIn.signIn()
        }
        #expect(await rig.sessions.session() == nil)
        rig.server.answer(nil)
        try await rig.signIn.signIn()
        #expect(rig.apple.nonces.count == 2)
        #expect(Set(rig.apple.nonces).count == 2)
    }

    @Test func tooManyAttemptsSaysWhenToTryAgain() async throws {
        let rig = try SignInRig.make()
        rig.server.answer(.init(status: 429, headers: ["Retry-After": "120"], text: #"{"error":"rate_limited"}"#))
        await #expect(throws: SyncServiceSignInError.server(.retryLater(SignInRig.t0.addingTimeInterval(120)))) {
            try await rig.signIn.signIn()
        }
    }

    @Test func noNetworkIsOffline() async throws {
        let rig = try SignInRig.make()
        rig.server.goOffline()
        await #expect(throws: SyncServiceSignInError.server(.offline)) { try await rig.signIn.signIn() }
        #expect(await rig.sessions.session() == nil)
    }

    @Test func aRefusedTokenIsSignedOutAndKeepsNothing() async throws {
        let rig = try SignInRig.make()
        rig.server.answer(.init(status: 401, text: #"{"error":"unauthorized"}"#))
        await #expect(throws: SyncServiceSignInError.server(.signedOut)) { try await rig.signIn.signIn() }
        #expect(await rig.sessions.session() == nil)
    }

    @Test func anEmptySessionIsNotKept() async throws {
        let rig = try SignInRig.make()
        rig.server.answer(.init(status: 200, text: #"{"session":"","reader":{"id":"reader-0001"}}"#))
        await #expect(throws: SyncServiceSignInError.server(.badResponse("an empty session"))) { try await rig.signIn.signIn() }
        #expect(await rig.sessions.session() == nil)
    }
}

// MARK: - Signing out

@Suite struct SyncServiceSigningOut {
    @Test func signingOutEndsTheSessionOnTheServerAndHere() async throws {
        let rig = try SignInRig.make()
        try await rig.signIn.signIn()
        try await rig.store.setSyncServiceFeeds(on: true)
        #expect(await rig.signIn.signOut())
        let request = try #require(rig.server.requests.last)
        #expect(request.httpMethod == "DELETE")
        #expect(request.url?.path == "/v1/session")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer session-1")
        #expect(rig.server.live == 0)
        #expect(await rig.sessions.session() == nil)
        #expect(try rig.credentials.accounts().isEmpty)
        // The switch belongs to every device, so it stays.
        #expect(try await rig.store.isSyncServiceFeedsOn())
    }

    @Test func offlineStillForgetsTheSessionHere() async throws {
        let rig = try SignInRig.make()
        try await rig.signIn.signIn()
        rig.server.goOffline()
        #expect(await rig.signIn.signOut() == false)
        #expect(await rig.sessions.session() == nil)
    }

    @Test func aSessionTheServerAlreadyForgotSignsOut() async throws {
        let rig = try SignInRig.make()
        try await rig.signIn.signIn()
        rig.server.answer(.init(status: 401, text: #"{"error":"unauthorized"}"#))
        #expect(await rig.signIn.signOut())
        #expect(await rig.sessions.session() == nil)
    }
}

// MARK: - Deleting the reader

@Suite struct SyncServiceDeletingTheReader {
    @Test func deletingSendsANewAppleResultAndTurnsTheSwitchOff() async throws {
        let rig = try SignInRig.make()
        try await rig.signIn.signIn()
        try await rig.signIn.setFeeds(on: true)
        try await rig.signIn.deleteReader()
        #expect(rig.apple.nonces.count == 2)
        let request = try #require(rig.server.requests.last)
        #expect(request.httpMethod == "DELETE")
        #expect(request.url?.path == "/v1/reader")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer session-1")
        let deletion = try SyncServiceCoding.decoder().decode(ReaderDeletion.self, from: request.httpBody ?? Data())
        #expect(deletion.identityToken == FakeAppleSignIn.token(for: rig.apple.nonces[1]))
        #expect(SyncServiceNonce.hash(deletion.nonce) == rig.apple.nonces[1])
        #expect(deletion.authorizationCode == "code-\(rig.apple.nonces[1].prefix(8))")
        #expect(rig.server.deleted == 1)
        #expect(await rig.sessions.session() == nil)
        #expect(try await !rig.store.isSyncServiceFeedsOn())
    }

    @Test func theDeletionBodyIsTheContracts() throws {
        let fixture = try SyncServiceClientRequests.fixture("reader-deletion.json")
        let deletion = ReaderDeletion(identityToken: "header.payload.signature", nonce: "nonce-9876543210", authorizationCode: "code-0123456789")
        #expect(try SyncServiceCoding.decoder().decode(ReaderDeletion.self, from: fixture) == deletion)
    }

    @Test func closingTheAppleSheetDeletesNothing() async throws {
        let rig = try SignInRig.make(apple: FakeAppleSignIn([nil, .cancelled]))
        try await rig.signIn.signIn()
        try await rig.signIn.setFeeds(on: true)
        await #expect(throws: SyncServiceSignInError.cancelled) { try await rig.signIn.deleteReader() }
        #expect(rig.server.requests.count == 1)
        #expect(rig.server.deleted == 0)
        #expect(await rig.sessions.session() != nil)
        #expect(try await rig.store.isSyncServiceFeedsOn())
    }

    @Test func whenAppleFailsTheReaderCanDeleteWithoutIt() async throws {
        let rig = try SignInRig.make(apple: FakeAppleSignIn([nil, .failed]))
        try await rig.signIn.signIn()
        await #expect(throws: SyncServiceSignInError.appleFailed) { try await rig.signIn.deleteReader() }
        #expect(rig.server.deleted == 0)
        try await rig.signIn.deleteReaderWithoutApple()
        let request = try #require(rig.server.requests.last)
        #expect(request.url?.path == "/v1/reader")
        #expect(request.httpBody == nil)
        #expect(rig.server.deleted == 1)
        #expect(await rig.sessions.session() == nil)
    }

    /// The server refused the new Apple result (another Apple Account):
    /// nothing was deleted, and the device stays signed in.
    @Test func aRefusedResultKeepsTheSessionAndTheSwitch() async throws {
        let rig = try SignInRig.make()
        try await rig.signIn.signIn()
        try await rig.signIn.setFeeds(on: true)
        rig.server.answer(.init(status: 401, text: #"{"error":"unauthorized"}"#))
        await #expect(throws: SyncServiceSignInError.server(.refused(status: 401, code: "unauthorized"))) {
            try await rig.signIn.deleteReader()
        }
        #expect(await rig.sessions.session() != nil)
        #expect(try await rig.store.isSyncServiceFeedsOn())
    }

    @Test func aServerThatCantDeleteYetDeletesNothingHere() async throws {
        let rig = try SignInRig.make()
        try await rig.signIn.signIn()
        rig.server.answer(.init(status: 503, headers: ["Retry-After": "60"], text: #"{"error":"unavailable"}"#))
        await #expect(throws: SyncServiceSignInError.server(.retryLater(SignInRig.t0.addingTimeInterval(60)))) {
            try await rig.signIn.deleteReader()
        }
        #expect(await rig.sessions.session() != nil)
    }

    @Test func deletingNeedsASession() async throws {
        let rig = try SignInRig.make()
        await #expect(throws: SyncServiceSignInError.server(.signedOut)) { try await rig.signIn.deleteReader() }
        #expect(rig.apple.nonces.isEmpty)
    }
}

// MARK: - The switch

@Suite struct SyncServiceSwitchNeedsASession {
    @Test func theSwitchWontTurnOnWithoutASession() async throws {
        let rig = try SignInRig.make()
        await #expect(throws: SyncServiceError.signedOut) { try await rig.signIn.setFeeds(on: true) }
        #expect(try await !rig.store.isSyncServiceFeedsOn())
        try await rig.signIn.signIn()
        try await rig.signIn.setFeeds(on: true)
        #expect(try await rig.store.isSyncServiceFeedsOn())
    }

    @Test func theSwitchGoesOffWithoutASession() async throws {
        let rig = try SignInRig.make()
        // On from another device.
        try await rig.store.setSyncServiceFeeds(on: true)
        try await rig.signIn.setFeeds(on: false)
        #expect(try await !rig.store.isSyncServiceFeedsOn())
    }

    @Test func theSwitchIsWatched() async throws {
        let rig = try SignInRig.make()
        var values = rig.store.observeSyncServiceFeedsOn().makeAsyncIterator()
        #expect(try await values.next() == false)
        try await rig.store.setSyncServiceFeeds(on: true)
        #expect(try await values.next() == true)
    }

    /// The feeds path follows the session: signed in with the switch on,
    /// a pass reads from the server; signed out, it fetches itself.
    @Test func thePassConnectorFollowsTheSession() async throws {
        let rig = try SignInRig.make()
        let feeds = SyncServiceFeeds(store: rig.store, client: rig.signIn.client)
        let direct = DirectFetches()
        try await rig.signIn.signIn()
        try await rig.signIn.setFeeds(on: true)
        #expect(try await feeds.feedConnector(direct: direct) is SyncServiceConnector)
        await rig.signIn.signOut()
        #expect(try await feeds.feedConnector(direct: direct) as? DirectFetches === direct)
    }
}

@Suite struct KeychainSignInTests {
    let server = FakeSessionServer.origin
    let shared = InMemoryCredentialStore()
    let local = InMemoryCredentialStore()
    let invitation = KeychainInvitation(user: "example-user", grant: String(repeating: "A", count: 43))

    func install() throws {
        let name = "invite " + SyncServiceSessionStore.account(for: server) + " " + SyncServiceNonce.hash(invitation.grant)
        try shared.save(invitation, for: name)
    }

    @Test func manualSignInWinsWhileAppleChecksTheInvitation() async throws {
        try install()
        let store = try InfluxStore.inMemory()
        try await store.setSyncServiceFeeds(on: true)
        let sessions = SyncServiceSessionStore(server: server, credentials: local, invitations: shared)
        let http = FakeHTTPClient { _ in .init(status: 500) }
        let client = SyncServiceClient(server: server, sessions: sessions, http: http)
        let manual = SyncServiceSession(token: "manual", readerID: "another")
        let retry = await sessions.syncSignIn(client: client, store: store) { _ in
            try? await sessions.keep(manual)
            return true
        }
        #expect(!retry)
        #expect(http.requests.isEmpty)
        #expect(await sessions.session() == manual)
    }

    @Test func onlyARefusedInvitationIsRemoved() async throws {
        try install()
        let store = try InfluxStore.inMemory()
        try await store.setSyncServiceFeeds(on: true)
        let sessions = SyncServiceSessionStore(server: server, credentials: local, invitations: shared)
        let http = FakeHTTPClient { _ in throw ConnectorError.offline }
        let client = SyncServiceClient(server: server, sessions: sessions, http: http)
        #expect(await sessions.syncSignIn(client: client, store: store, authorized: { _ in true }))
        #expect(try shared.accounts().count == 1)
        http.respond { _ in .init(status: 401) }
        #expect(await sessions.syncSignIn(client: client, store: store, authorized: { _ in true }))
        #expect(try shared.accounts().isEmpty)
        #expect(try local.accounts().isEmpty)
        #expect(http.requests.count == 2)
        for request in http.requests {
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(request.url?.absoluteString == "https://sync.example.com/v1/session/keychain")
        }
    }

    @Test func anEarlyRetryDoesNotSpendAnotherSignInAttempt() async throws {
        try install()
        let store = try InfluxStore.inMemory()
        try await store.setSyncServiceFeeds(on: true)
        let sessions = SyncServiceSessionStore(server: server, credentials: local, invitations: shared)
        let http = FakeHTTPClient { _ in .init(status: 429, headers: ["Retry-After": "90"]) }
        let client = SyncServiceClient(server: server, sessions: sessions, http: http)
        for _ in 0..<2 {
            #expect(await sessions.syncSignIn(client: client, store: store, authorized: { _ in true }))
        }
        #expect(http.requests.count == 1)
        #expect(try shared.accounts().count == 1)
    }

    @Test func failedLocalSaveDiscardsOnlyTheNewSession() async throws {
        struct Unwritable: CredentialStore {
            struct Failure: Error {}
            func data(for account: String) throws -> Data? { nil }
            func setData(_ data: Data, for account: String) throws { throw Failure() }
            func deleteData(for account: String) throws {}
            func accounts() throws -> [String] { [] }
        }
        try install()
        let store = try InfluxStore.inMemory()
        try await store.setSyncServiceFeeds(on: true)
        let sessions = SyncServiceSessionStore(server: server, credentials: Unwritable(), invitations: shared)
        let http = FakeHTTPClient { request in
            if request.httpMethod == "DELETE" { return .init(status: 204) }
            return .init(text: #"{"reader":{"id":"reader"},"session":"new-device"}"#)
        }
        let client = SyncServiceClient(server: server, sessions: sessions, http: http)
        #expect(await sessions.syncSignIn(client: client, store: store, authorized: { _ in true }))
        #expect(await sessions.session() == nil)
        #expect(http.requests.map { $0.httpMethod } == ["POST", "DELETE"])
        #expect(http.requests.last?.url?.path == "/v1/session")
        #expect(http.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer new-device")
        #expect(try shared.accounts().count == 1)
    }

    @Test func invitationIsScopedToItsServer() async throws {
        try install()
        let store = try InfluxStore.inMemory()
        try await store.setSyncServiceFeeds(on: true)
        let other = URL(string: "https://other.example.com")!
        let sessions = SyncServiceSessionStore(server: other, credentials: local, invitations: shared)
        let http = FakeHTTPClient { _ in .init(status: 500) }
        let client = SyncServiceClient(server: other, sessions: sessions, http: http)
        #expect(await sessions.syncSignIn(client: client, store: store, authorized: { _ in true }))
        #expect(http.requests.isEmpty)
    }

    @Test func revokedDeviceStaysOutUntilManualSignIn() async throws {
        try install()
        let store = try InfluxStore.inMemory()
        try await store.setSyncServiceFeeds(on: true)
        let sessions = SyncServiceSessionStore(server: server, credentials: local, invitations: shared)
        let prior = SyncServiceSession(token: "prior", readerID: "reader")
        try await sessions.keep(prior)
        await sessions.refused(prior)
        let next = SyncServiceSessionStore(server: server, credentials: local, invitations: shared)
        let http = FakeHTTPClient { _ in .init(status: 500) }
        let client = SyncServiceClient(server: server, sessions: next, http: http)
        #expect(await next.syncSignIn(client: client, store: store, authorized: { _ in true }) == false)
        #expect(await next.session() == nil)
        #expect(try shared.accounts().count == 1)
        #expect(http.requests.isEmpty)
        let fresh = SyncServiceSession(token: "fresh", readerID: "reader")
        try await next.keep(fresh)
        #expect(await next.session() == fresh)
    }

    @Test func oldSessionAndDifferentAccountNeverPublishAnInvitation() async throws {
        try local.save(["token": "legacy", "readerID": "reader"], for: SyncServiceSessionStore.account(for: server))
        let store = try InfluxStore.inMemory()
        try await store.setSyncServiceFeeds(on: true)
        let sessions = SyncServiceSessionStore(server: server, credentials: local, invitations: shared)
        let body = try SyncServiceCoding.encoder().encode(invitation)
        let http = FakeHTTPClient { _ in .init(body: body) }
        let client = SyncServiceClient(server: server, sessions: sessions, http: http)
        #expect(await sessions.syncSignIn(client: client, store: store, authorized: { _ in false }))
        #expect(try shared.accounts().isEmpty)
        #expect(await sessions.syncSignIn(client: client, store: store, authorized: { _ in true }) == false)
        #expect(try shared.accounts().count == 1)
        try await sessions.forget()
        #expect(try shared.accounts().isEmpty)
    }
}
