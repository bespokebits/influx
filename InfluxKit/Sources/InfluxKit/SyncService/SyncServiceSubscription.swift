import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The subscription to Influx Sync (docs/sync-contract.md, "The
// subscription"). The app is free; the server serves a reader's feeds only
// while their subscription is active, unless the server says it doesn't
// require one. The purchase itself is the app's, through StoreKit; this
// file holds the bodies, the client calls and what a device keeps of the
// answer, with no UI.

extension SyncServiceContract.Path {
    /// `GET` reads the reader's subscription; `POST` hands the server a
    /// purchase.
    public static let subscription = "/v1/subscription"
}

extension SyncServiceErrorCode {
    /// 403: the route serves only a reader whose subscription is active,
    /// and this reader's isn't. Sign-in, sign-out, deletion and the
    /// subscription routes never answer it.
    public static let subscriptionRequired = Self(rawValue: "subscription_required")
    /// 403: the server doesn't take this purchase for this reader. The
    /// answer never says why.
    public static let purchaseRefused = Self(rawValue: "purchase_refused")
}

/// `GET /v1/subscription`, and the answer to `POST /v1/subscription`: the
/// reader's subscription as the server knows it.
public struct SyncSubscription: Codable, Sendable, Hashable {
    /// The token a purchase must carry, as StoreKit's
    /// `Product.PurchaseOption.appAccountToken(_:)`: a UUID the server makes
    /// for the reader. It is the same on every device of the reader and in
    /// both apps. A purchase with another token, or none, doesn't count for
    /// this reader.
    public var accountToken: String
    /// Whether this server serves the reader's feeds only while the
    /// subscription is active. False on a server that runs without the
    /// requirement: it serves every reader.
    public var required: Bool
    /// Whether the subscription is active now, by the App Store's account
    /// of it (a billing grace period counts).
    public var active: Bool
    /// When the paid period the server knows of ends or ended; nil when it
    /// knows of no purchase.
    public var expiresAt: Date?

    public init(accountToken: String, required: Bool, active: Bool, expiresAt: Date?) {
        self.accountToken = accountToken
        self.required = required
        self.active = active
        self.expiresAt = expiresAt
    }

    /// Whether the server serves the reader's feeds now.
    public var serves: Bool { active || !required }

    /// The token as a UUID, for StoreKit; nil when the server sent text
    /// that isn't one.
    public var accountTokenUUID: UUID? { UUID(uuidString: accountToken) }
}

/// `POST /v1/subscription`: a purchase for the server to check.
public struct PurchaseRequest: Codable, Sendable, Hashable {
    /// The signed transaction StoreKit gave the app
    /// (`VerificationResult.jwsRepresentation` of the `Transaction`), as it
    /// came.
    public var signedTransaction: String

    public init(signedTransaction: String) {
        self.signedTransaction = signedTransaction
    }
}

extension SyncServiceError {
    /// Whether the server refused because the reader's subscription isn't
    /// active (403 `subscription_required`).
    public var isSubscriptionRequired: Bool {
        self == .refused(status: 403, code: SyncServiceErrorCode.subscriptionRequired.rawValue)
    }

    /// Whether the server refused the purchase a device handed it (403
    /// `purchase_refused`).
    public var isPurchaseRefused: Bool {
        self == .refused(status: 403, code: SyncServiceErrorCode.purchaseRefused.rawValue)
    }
}

extension SyncServiceClient {
    /// `GET /v1/subscription`: the reader's subscription, with the token a
    /// purchase must carry.
    public func subscription() async throws(SyncServiceError) -> SyncSubscription {
        var request = URLRequest(url: url(SyncServiceContract.Path.subscription))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try decodeSubscription(await send(request))
    }

    /// `POST /v1/subscription`: hands the server `signedTransaction`, the
    /// signed transaction of a purchase StoreKit made with this reader's
    /// `accountToken`, and returns the subscription as the server then
    /// knows it. A purchase the server doesn't take throws
    /// `.refused(status: 403, code: "purchase_refused")`.
    public func submitPurchase(signedTransaction: String, as bound: SyncServiceSession? = nil) async throws(SyncServiceError) -> SyncSubscription {
        var request = URLRequest(url: url(SyncServiceContract.Path.subscription))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            request.httpBody = try SyncServiceCoding.encoder().encode(PurchaseRequest(signedTransaction: signedTransaction))
        } catch {
            throw .badResponse("purchase")
        }
        return try decodeSubscription(await send(request, as: bound))
    }

    private func decodeSubscription(_ data: Data) throws(SyncServiceError) -> SyncSubscription {
        do {
            return try SyncServiceCoding.decoder().decode(SyncSubscription.self, from: data)
        } catch {
            throw .badResponse("not a subscription")
        }
    }
}

/// This device's subscription state for `SyncServiceFeeds` and
/// `SyncServicePlaces`. The first read after launch refreshes it in memory.
///
/// When a served route answers `subscription_required`, the device fetches
/// the reader's feeds itself, as it does with no session, and shows no
/// problem on them. It asks the server again after `recheckAfter`, or as
/// soon as the app reads the subscription or hands it a purchase that
/// makes it active.
public actor SyncServiceSubscription {
    /// How long after a refusal the device reads its feeds itself before it
    /// tries the server again.
    public static let recheckAfter: TimeInterval = 60 * 60

    public nonisolated let client: SyncServiceClient
    private let recheckAfter: TimeInterval
    private let now: @Sendable () -> Date

    /// The subscription the server last answered with, if this device asked.
    public private(set) var last: SyncSubscription?
    /// When a served route last refused for want of a subscription; nil
    /// once the server serves again.
    public private(set) var refusedAt: Date? {
        didSet {
            if (oldValue == nil) != (refusedAt == nil) { refusals.continuation.yield(refusedAt != nil) }
        }
    }

    /// The settings screen also hears a refusal on a feed or place request.
    private nonisolated let refusals = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
    public nonisolated var refusalChanges: AsyncStream<Bool> { refusals.stream }
    let requiresPurchase: Bool
    private var checkedSession: SyncServiceSession?
    private var purchaseRevision = 0
    private weak var purchases: SyncServicePurchases?

    /// Recheck through the running purchase manager so Settings and the
    /// change stream see a renewal and an offline check gets retried.
    func recheckThrough(_ purchases: SyncServicePurchases) {
        self.purchases = purchases
    }

    public init(client: SyncServiceClient, requiresPurchase: Bool = false, recheckAfter: TimeInterval = SyncServiceSubscription.recheckAfter,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client
        self.requiresPurchase = requiresPurchase
        self.recheckAfter = recheckAfter
        self.now = now
    }

    /// Whether the reader's feeds are refused for want of a subscription:
    /// what Settings says when they are fetched on this device.
    public var isLapsed: Bool { refusedAt != nil }

    /// Whether this device should ask the server for the reader's feeds:
    /// false for `recheckAfter` after a refusal.
    public func allowsServedFeeds() async -> Bool {
        guard requiresPurchase else { return canRetry }
        guard let session = await client.sessions.session(), checkedSession == session, canRetry else { return false }
        if refusedAt != nil {
            // Claim this interval before suspending. A simultaneous place
            // or feed pass must not start another check or use stale access.
            refusedAt = now()
            if let purchases {
                await purchases.refresh()
            } else {
                _ = try? await refresh()
            }
            guard await client.sessions.session() == session else { return false }
        }
        return checkedSession == session && last?.active == true && refusedAt == nil
    }

    private var canRetry: Bool {
        guard let refusedAt else { return true }
        let elapsed = now().timeIntervalSince(refusedAt)
        return elapsed >= recheckAfter || elapsed < 0
    }

    /// A served route answered `subscription_required`.
    func noteRefused() {
        if refusedAt == nil || canRetry { refusedAt = now() }
        if let last, last.serves { self.last = SyncSubscription(accountToken: last.accountToken, required: last.required, active: false, expiresAt: last.expiresAt) }
    }

    /// A served route answered.
    func noteServed() {
        // A request started before a refusal cannot restore a purchase.
        guard !requiresPurchase || last?.active == true else { return }
        refusedAt = nil
    }

    /// Takes in what the server answered about the subscription.
    func note(_ subscription: SyncSubscription) {
        last = subscription
        if requiresPurchase ? subscription.active : subscription.serves {
            refusedAt = nil
        } else if requiresPurchase || refusedAt == nil {
            refusedAt = now()
        }
    }

    /// Reads the subscription from the server (`GET /v1/subscription`).
    @discardableResult
    public func refresh() async throws(SyncServiceError) -> SyncSubscription {
        let session = await client.sessions.session()
        let revision = purchaseRevision
        let subscription = try await client.subscription()
        guard session == (await client.sessions.session()) else { throw .signedOut }
        // A read begun before an approval or refund can still carry the
        // previous subscription. Keep the later answer for this session.
        if revision != purchaseRevision, session == checkedSession, let last { return last }
        checkedSession = session
        note(subscription)
        return subscription
    }

    /// Hands the server a purchase (`POST /v1/subscription`); see
    /// `SyncServiceClient.submitPurchase`.
    @discardableResult
    public func submitPurchase(signedTransaction: String, as bound: SyncServiceSession? = nil) async throws(SyncServiceError) -> SyncSubscription {
        let session = await client.sessions.session()
        guard bound == nil || bound == session else { throw .signedOut }
        let subscription: SyncSubscription
        do {
            subscription = try await client.submitPurchase(signedTransaction: signedTransaction, as: session)
        } catch {
            guard session == (await client.sessions.session()) else { throw .signedOut }
            throw error
        }
        guard session == (await client.sessions.session()) else { throw .signedOut }
        purchaseRevision += 1
        checkedSession = session
        note(subscription)
        return subscription
    }
}

extension InfluxStore {
    /// Forgets the feed list this device last sent for `key`, so the next
    /// read sends it again and reads from the start. A server that stopped
    /// serving the reader may drop their list (30 days after the
    /// subscription lapsed), and a device that thought it held the list
    /// would never send it again.
    func forgetPushedFeeds(key: String) async throws {
        try await writer.write { db in
            guard var state = try ServedFeedState.fetchOne(db, key: key), state.pushedFeeds != nil else { return }
            state.pushedFeeds = nil
            try state.update(db)
        }
    }
}
