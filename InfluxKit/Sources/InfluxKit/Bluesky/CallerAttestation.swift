import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The platform's App Attest service: `DCAppAttestService` in the app, a
/// fake in tests. InfluxKit builds on Linux, which has no DeviceCheck, so
/// the app passes this in.
public protocol AppAttestService: Sendable {
    /// Whether this device and build can attest at all.
    var isSupported: Bool { get }
    /// A new key in the Secure Enclave, named by its key ID (base64).
    func generateKey() async throws -> String
    /// Apple's attestation of the key, over `clientDataHash`.
    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data
    /// An assertion by the key over `clientDataHash`.
    func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data
}

/// What an `AppAttestService` throws that the attestation acts on.
public enum AppAttestError: Error, Hashable, Sendable {
    /// The platform no longer has the key, as after a reinstall or a
    /// restore onto another device: a new one has to be registered.
    case invalidKey
    /// The platform's service failed otherwise, with this error code
    /// (`DCError`'s in the app). The request goes without attestation, and
    /// says why.
    case failed(code: Int)
}

/// Proves to the OAuth Worker that a request comes from a genuine Influx
/// install (ADR 0033). The install registers an App Attest key once, and
/// each request then carries an assertion by it over the request's exact
/// body, which names a fresh challenge.
///
/// Challenge, assertion and request run as one step, one at a time:
/// concurrent requests wait their turn, because assertions reaching the
/// Worker out of counter order are refused. One instance serves every
/// Worker host, which share one key store.
public actor CallerAttestation {
    /// The platform the Worker checks the key for.
    public enum Platform: String, Sendable {
        case ios
        case mac
    }

    /// The registered key's ID, base64.
    static let keyHeader = "X-Influx-Key"
    /// The assertion, base64, over SHA-256 of the exact body.
    static let assertionHeader = "X-Influx-Assertion"
    /// The registered key ID's entry in `keys`.
    static let keyAccount = "app-attest-key"
    /// On a request that goes without attestation, why: one of a fixed set
    /// of reasons, which the Worker counts by app, so a failure on a device
    /// shows without its logs.
    static let unattestedHeader = "X-Influx-Unattested"
    /// On a request that goes without attestation, the platform (`ios` or
    /// `mac`): the iPhone and the Mac send the same User-Agent.
    static let platformHeader = "X-Influx-Platform"
    /// When this install last replaced a key the platform couldn't sign
    /// with, as seconds since 1970, in `keys`.
    static let replacedAccount = "app-attest-replaced"
    /// The key ID of the last such replacement, in `keys`, so every later
    /// failure of that key, in any launch, says `reassert`.
    static let replacementAccount = "app-attest-replacement"
    /// How long after replacing a key the install may replace one again.
    /// Apple counts every key it attests for a device, so a platform that
    /// fails for every key costs at most one a day.
    static let replaceInterval: TimeInterval = 24 * 60 * 60

    public nonisolated let service: any AppAttestService
    let keys: any CredentialStore
    let http: any HTTPClient
    let sha256: @Sendable (Data) -> Data
    let platform: Platform
    let appID: String
    let now: @Sendable () -> Date

    /// The registered key, once read from `keys`; nil inside when there is
    /// none.
    private var cachedKey: String??
    /// Set when this install couldn't register a key in this run. Until the
    /// next launch its requests go unattested, so a failing registration
    /// doesn't make a new key (which Apple counts) on every request.
    private var cannotRegister = false
    /// Why registering stopped for this run, sent with the requests that
    /// then go without attestation.
    private var registerFailure = "register-paused"
    /// Set once the Worker refuses this build (403 `app_not_accepted`). No
    /// new key can fix that, so for the rest of this run every call fails
    /// at once, without asking Apple for a key or the Worker again.
    private var notAccepted = false
    /// Set once this run has made a key that isn't registered yet, so a
    /// throttled registration knows a retry would make a second one.
    private var madeUnregisteredKey = false
    /// Set once this run has replaced a key, or tried to.
    private var replacedThisRun = false
    /// The stored key's assertions the platform has failed in a row this
    /// run. A key is replaced only on the second, never on a first failure.
    private var failedAssertions = 0
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// `keys` keeps the registered key ID, on this device only (the key
    /// itself never leaves it); `appID` is the app's bundle ID; `now`
    /// dates key replacements.
    public init(
        service: any AppAttestService, keys: any CredentialStore, http: any HTTPClient, crypto: OAuthCrypto, platform: Platform, appID: String,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.service = service
        self.keys = keys
        self.http = http
        sha256 = crypto.sha256
        self.platform = platform
        self.appID = appID
        self.now = now
    }

    /// POSTs the JSON `body` makes to `url`, attested where the platform
    /// can attest. `body` gets the challenge to name, or nil for a request
    /// that goes without attestation. Returns the Worker's answer, except
    /// for 403 `app_not_accepted`, which throws `BlueskyError.appNotAccepted`.
    ///
    /// A 401 `key_unknown` registers a new key and retries; a 401
    /// `attestation_required` retries once on the same key with a fresh
    /// challenge, and registers a new key only if that also fails. One call
    /// registers at most once. An install that can't register (the platform
    /// fails, or the Worker refuses the attestation for anything but
    /// policy) asks without attestation, and the Worker decides.
    ///
    /// A stored key the platform fails to sign with twice in a row (any
    /// DeviceCheck error but `invalidKey`) is replaced once: a new key is
    /// registered, and the old one is kept until it is. An install
    /// replaces a key this way at most once a day (`replaceInterval`).
    public func send(to url: URL, body: @Sendable (_ challenge: String?) throws -> Data) async throws -> (Data, HTTPURLResponse) {
        guard service.isSupported else { return try await unattested(url, body, because: "unsupported") }
        await takeTurn()
        defer { endTurn() }
        try Task.checkCancellation()
        if notAccepted { throw BlueskyError.appNotAccepted }
        let origin = BlueskyOAuth.origin(url)
        var registered = false
        var retried = false
        var replaced = false
        while true {
            let key: String
            switch try await self.key(origin: origin, registered: &registered) {
            case let .key(found): key = found
            case let .none(reason): return try await unattested(url, body, because: reason)
            }
            var request: URLRequest
            let assertion: Data
            do {
                let challenge = try await challenge(origin)
                request = Self.request(url, try body(challenge))
                assertion = try await service.generateAssertion(key, clientDataHash: sha256(request.httpBody ?? Data()))
                failedAssertions = 0
            } catch AppAttestError.invalidKey {
                // The key is gone from this device: a new one, once.
                forgetKey()
                if registered { return try await unattested(url, body, because: "key-lost") }
                continue
            } catch let error as CannotAttest {
                AuthLog.cannotAttest(error.reason)
                return try await unattested(url, body, because: error.code)
            } catch let error where Self.isServiceFailure(error) {
                AuthLog.cannotAttest("assertion: \(error)")
                failedAssertions += 1
                if !registered, failedAssertions >= 2, case AppAttestError.failed = error, mayReplaceKey() {
                    // A key this install has kept but can no longer sign
                    // with: a new one, keeping the old until it registers.
                    registered = true
                    replaced = true
                    noteReplacement()
                    switch try await registerKey(origin: origin) {
                    case let .key(new):
                        try? keys.setData(Data(new.utf8), for: Self.replacementAccount)
                        continue
                    case let .none(reason): return try await unattested(url, body, because: reason)
                    }
                }
                // "reassert": a replacement key fails too, so the key wasn't the cause.
                let step = replaced || isReplacement(key) ? "reassert" : "assert"
                return try await unattested(url, body, because: Self.reason(step, error))
            }
            request.setValue(key, forHTTPHeaderField: Self.keyHeader)
            request.setValue(assertion.base64EncodedString(), forHTTPHeaderField: Self.assertionHeader)
            let (data, response) = try await http.send(request)
            switch Self.refusal(data, response) {
            case "key_unknown" where response.statusCode == 401 && !registered:
                forgetKey()
            case "attestation_required" where response.statusCode == 401 && !retried:
                retried = true
            case "attestation_required" where response.statusCode == 401 && !registered:
                forgetKey()
            case "app_not_accepted" where response.statusCode == 403:
                // Only another build can fix this: no retry, no new key.
                notAccepted = true
                throw BlueskyError.appNotAccepted
            default:
                return (data, response)
            }
        }
    }

    // MARK: The key

    /// The registered key, or why the request goes without one.
    private enum KeyLookup {
        case key(String)
        case none(reason: String)
    }

    /// The registered key, registering one if there is none and this call
    /// hasn't registered yet; otherwise why the request has to go
    /// unattested.
    private func key(origin: URL, registered: inout Bool) async throws -> KeyLookup {
        do {
            if let key = try storedKey() { return .key(key) }
        } catch {
            // The keychain can't be read, as before the device's first
            // unlock. There may be a key, so none is made in its place, and
            // the next request looks again.
            AuthLog.cannotAttest("key: \(type(of: error))")
            return .none(reason: "register-paused")
        }
        if cannotRegister { return .none(reason: registerFailure) }
        // This call registered and the key is gone again at once.
        guard !registered else { return .none(reason: "key-lost") }
        registered = true
        return try await registerKey(origin: origin)
    }

    /// Registers a new key and keeps it in place of any stored one, or
    /// says why the request has to go unattested. A key already stored
    /// stays if registering fails.
    private func registerKey(origin: URL) async throws -> KeyLookup {
        let failure: String
        do {
            let key = try await register(origin: origin)
            cachedKey = .some(key)
            // Kept in memory for this run even if the keychain refuses it.
            try? keys.setData(Data(key.utf8), for: Self.keyAccount)
            return .key(key)
        } catch {
            // Once a key is made, any failure to register it (throttled,
            // the Worker down, the network gone) stops registering for this
            // run: a new key each request would spend Apple's allowance.
            // Before a key is made, the next request may simply try again.
            if madeUnregisteredKey { cannotRegister = true }
            switch error {
            case BlueskyError.appNotAccepted:
                notAccepted = true
                throw error
            case let error as CannotAttest:
                // The Worker's answer: retried later unless a key was made.
                AuthLog.cannotAttest(error.reason)
                failure = error.code
            case let error as PlatformFailure:
                // Apple's service failed: this device can't attest now, and
                // asking again each request could make keys.
                AuthLog.cannotAttest("registration: \(error.underlying)")
                cannotRegister = true
                failure = Self.reason(error.step, error.underlying)
            case _ where Self.isServiceFailure(error):
                // Anything else that failed the same way.
                AuthLog.cannotAttest("registration: \(error)")
                cannotRegister = true
                failure = "register-failed-other"
            default:
                throw error
            }
        }
        if cannotRegister { registerFailure = failure }
        return .none(reason: failure)
    }

    /// Throws when `keys` can't be read, which says nothing of whether
    /// there is a key.
    private func storedKey() throws -> String? {
        if let cachedKey { return cachedKey }
        let stored = try keys.data(for: Self.keyAccount).map { String(decoding: $0, as: UTF8.self) }
        cachedKey = .some(stored)
        return stored
    }

    private func forgetKey() {
        cachedKey = .some(nil)
        try? keys.deleteData(for: Self.keyAccount)
    }

    /// Whether a key the platform can't sign with may be replaced now: once
    /// a run, and not within `replaceInterval` of the last replacement, nor
    /// while the date of that one can't be read. A
    /// date in the future (the clock moved back) doesn't block it.
    private func mayReplaceKey() -> Bool {
        guard !replacedThisRun else { return false }
        let stored: Data?
        do { stored = try keys.data(for: Self.replacedAccount) } catch { return false }
        guard let stored, let last = TimeInterval(String(decoding: stored, as: UTF8.self))
        else { return true }
        let since = now().timeIntervalSince1970 - last
        return since < 0 || since >= Self.replaceInterval
    }

    /// Whether `key` is the one the last replacement registered.
    private func isReplacement(_ key: String) -> Bool {
        (try? keys.data(for: Self.replacementAccount)).flatMap { $0 }.map { String(decoding: $0, as: UTF8.self) } == key
    }

    /// Records a replacement before it's tried, so a failing one is not
    /// tried again on every launch.
    private func noteReplacement() {
        replacedThisRun = true
        try? keys.setData(Data(String(now().timeIntervalSince1970).utf8), for: Self.replacedAccount)
    }

    /// Makes a key, has Apple attest it over a fresh challenge, and
    /// registers it with the Worker.
    private func register(origin: URL) async throws -> String {
        struct Body: Encodable {
            var platform: String
            var appId: String
            var keyId: String
            var attestation: String
            var challenge: String
        }
        let challenge = try await challenge(origin)
        let key: String
        do {
            key = try await service.generateKey()
        } catch where Self.isServiceFailure(error) {
            throw PlatformFailure(step: "key", underlying: error)
        }
        madeUnregisteredKey = true
        let attestation: Data
        do {
            attestation = try await service.attestKey(key, clientDataHash: sha256(Data(challenge.utf8)))
        } catch where Self.isServiceFailure(error) {
            throw PlatformFailure(step: "attest", underlying: error)
        }
        let body = try JSONEncoder().encode(Body(
            platform: platform.rawValue, appId: appID, keyId: key, attestation: attestation.base64EncodedString(), challenge: challenge
        ))
        let (data, response) = try await http.send(Self.request(origin.appending(path: "oauth/register"), body))
        switch response.statusCode {
        case 201:
            madeUnregisteredKey = false
            return key
        case 403 where Self.refusal(data, response) == "app_not_accepted":
            throw BlueskyError.appNotAccepted
        case 429, 503:
            throw BlueskyError.rateLimited(until: DPoPRequest.rateLimitReset(response))
        default:
            throw CannotAttest(
                reason: "registration: HTTP \(response.statusCode) \(Self.refusal(data, response) ?? "")", code: "register-refused"
            )
        }
    }

    /// A fresh single-use challenge from the Worker.
    private func challenge(_ origin: URL) async throws -> String {
        struct Reply: Decodable { var challenge: String }
        let (data, response) = try await http.send(Self.request(origin.appending(path: "oauth/challenge"), nil))
        if response.statusCode == 429 || response.statusCode == 503 {
            throw BlueskyError.rateLimited(until: DPoPRequest.rateLimitReset(response))
        }
        guard response.statusCode == 200, let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw CannotAttest(reason: "challenge: HTTP \(response.statusCode)", code: "challenge-refused")
        }
        return reply.challenge
    }

    // MARK: Turns

    /// Waits until no other call is between its challenge and its answer.
    private func takeTurn() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Hands the turn to the next waiting call, if any.
    private func endTurn() {
        if waiting.isEmpty {
            busy = false
        } else {
            waiting.removeFirst().resume()
        }
    }

    // MARK: Helpers

    /// Why this install can't attest a request, which then goes without.
    struct CannotAttest: Error {
        var reason: String
        /// The reason the request names (`unattestedHeader`).
        var code: String
    }

    /// The platform's service failing while registering, at `step`.
    struct PlatformFailure: Error {
        var step: String
        var underlying: any Error
    }

    /// The reason a platform failure at `step` gives: the platform's error
    /// code when it has a small one, so the Worker's set stays fixed.
    static func reason(_ step: String, _ error: any Error) -> String {
        if case let AppAttestError.failed(code) = error, (0...9).contains(code) { return "\(step)-failed-dc\(code)" }
        return "\(step)-failed-other"
    }

    /// Sends the request without attestation, naming why.
    private func unattested(
        _ url: URL, _ body: @Sendable (_ challenge: String?) throws -> Data, because reason: String
    ) async throws -> (Data, HTTPURLResponse) {
        var request = Self.request(url, try body(nil))
        request.setValue(reason, forHTTPHeaderField: Self.unattestedHeader)
        request.setValue(platform.rawValue, forHTTPHeaderField: Self.platformHeader)
        return try await http.send(request)
    }

    /// A failure of the platform's App Attest service, as opposed to one
    /// that ends the request: cancellation, being offline, or an answer
    /// from the Worker.
    private static func isServiceFailure(_ error: any Error) -> Bool {
        !(error is CancellationError) && !(error is ConnectorError) && !(error is BlueskyError)
    }

    private static func request(_ url: URL, _ body: Data?) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    /// The Worker's `error` code in a 401 or 403.
    private static func refusal(_ data: Data, _ response: HTTPURLResponse) -> String? {
        struct Body: Decodable { var error: String }
        guard response.statusCode == 401 || response.statusCode == 403 else { return nil }
        return (try? JSONDecoder().decode(Body.self, from: data))?.error
    }
}
