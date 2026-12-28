#if DEBUG
// A stand-in Influx Sync and Sign in with Apple, for UI tests and the app's
// own tests. Compiled into debug builds only (Debug and Test), so no build
// that ships can be pointed at it, or at any server but the one its build
// setting names.
import Foundation
import InfluxKit

enum SyncServiceStub {
    /// The stand-in's address. Nothing is sent there: the stand-in answers
    /// in the process.
    static let server = URL(string: "https://sync.example.com")!

    /// The place key in memory, sealed with the system's cipher.
    static func placeKeys() -> SyncServicePlaceKeys {
        SyncServicePlaceKeys(store: InMemoryCredentialStore(), cipher: .system)
    }

    /// `-InfluxSyncServiceStub YES`, with the sample timeline, shows the
    /// Influx Sync section against the stand-in, for UI tests.
    static var isRequested: Bool { UserDefaults.standard.bool(forKey: "InfluxSyncServiceStub") }
    /// `-InfluxSyncServiceStubApple failed` (or `cancelled`) makes the
    /// stand-in Sign in with Apple fail that way.
    static var appleFailure: AppleSignInFailure? {
        switch UserDefaults.standard.string(forKey: "InfluxSyncServiceStubApple") {
        case "failed": .failed
        case "cancelled": .cancelled
        default: nil
        }
    }

    /// The feed the stand-in serves an article of.
    static let feed = "https://example.com/feed.xml"

    /// The reader's subscription on the stand-in server.
    enum Subscription: String {
        /// The server serves every reader, and the stand-in build names no
        /// product: no price, no button.
        case notRequired
        /// The server serves every reader, and the build sells the plan.
        case offered
        /// Required, and never bought.
        case required
        /// Required, and ended a day ago.
        case lapsed
    }

    /// `-InfluxSyncServiceStubSubscription required` (or `lapsed`, or
    /// `offered`); by default the stand-in serves every reader and sells
    /// nothing.
    static var subscription: Subscription {
        UserDefaults.standard.string(forKey: "InfluxSyncServiceStubSubscription").flatMap(Subscription.init) ?? .notRequired
    }

    /// The product, pages and App Store of the stand-in, or nil when it
    /// sells nothing. With
    /// `-InfluxSyncServiceStubPurchase pending` (or `cancelled`) a purchase
    /// ends that way; with `-InfluxSyncServiceStubRestorable YES` the App
    /// Store holds a subscription that only Restore Purchases finds.
    static var selling: SyncService.Selling? {
        guard subscription != .notRequired else { return nil }
        let defaults = UserDefaults.standard
        let store = StubAppStore(purchase: defaults.string(forKey: "InfluxSyncServiceStubPurchase"),
                                 restorable: defaults.bool(forKey: "InfluxSyncServiceStubRestorable"),
                                 trialUsed: subscription == .lapsed)
        return SyncService.Selling(productID: StubAppStore.productID, store: store,
                                   terms: URL(string: "https://example.com/terms"), privacy: URL(string: "https://example.com/privacy"),
                                   manage: { _ in })
    }

    /// The account token the stand-in gives the reader.
    static let accountToken = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
}

/// The App Store in a debug run: one product, purchases signed as
/// `stub.<token>.<n>`, which the stand-in server reads.
final class StubAppStore: AppStoreSubscriptions, @unchecked Sendable {
    static let productID = "com.example.influx.sync.monthly"
    private let lock = NSLock()
    private let purchaseEnds: String?
    private var restorable: Bool
    /// Whether this account has had the free trial: then it pays at once.
    private var trialUsed: Bool
    private var held: AppStoreEntitlement?
    private var next: UInt64 = 1

    init(purchase: String?, restorable: Bool, trialUsed: Bool = false) {
        purchaseEnds = purchase
        self.restorable = restorable
        self.trialUsed = trialUsed
    }

    private func transaction(token: UUID) -> AppStoreTransaction {
        let (id, isTrial) = lock.withLock { () -> (UInt64, Bool) in
            defer {
                next += 1
                trialUsed = true
            }
            return (next, !trialUsed)
        }
        let now = Date()
        return AppStoreTransaction(id: id, originalID: 1, productID: Self.productID,
                                   signedTransaction: "stub.\(token.uuidString.lowercased()).\(id)", appAccountToken: token,
                                   purchasedAt: now, expiresAt: now.addingTimeInterval(30 * 86_400), isFreeTrial: isTrial)
    }

    func product(id: String) async throws(AppStoreFailure) -> SubscriptionProduct? {
        SubscriptionProduct(id: Self.productID, displayName: "Influx Premium", displayPrice: "$3", period: SubscriptionPeriod(1, .month),
                            freeTrial: lock.withLock { trialUsed } ? nil : SubscriptionPeriod(1, .month))
    }

    func purchase(id: String, accountToken: UUID) async throws(AppStoreFailure) -> AppStorePurchaseResult {
        switch purchaseEnds {
        case "pending": return .pending
        case "cancelled": return .cancelled
        default:
            let bought = transaction(token: accountToken)
            lock.withLock { held = AppStoreEntitlement(transaction: bought, willAutoRenew: true) }
            return .purchased(bought)
        }
    }

    func entitlement(id: String) async -> AppStoreEntitlement? {
        lock.withLock { held }
    }

    func restore() async throws(AppStoreFailure) {
        let restoring = lock.withLock { () -> Bool in
            defer { restorable = false }
            return restorable
        }
        guard restoring else { return }
        let found = transaction(token: SyncServiceStub.accountToken)
        lock.withLock { held = AppStoreEntitlement(transaction: found, willAutoRenew: true) }
    }

    func finish(_ transaction: AppStoreTransaction) async {}

    private var reporting: AsyncStream<AppStoreTransaction>.Continuation?

    func updates(id: String) -> AsyncStream<AppStoreTransaction> {
        let (stream, continuation) = AsyncStream<AppStoreTransaction>.makeStream()
        lock.withLock { reporting = continuation }
        return stream
    }

    /// A purchase that waited for approval is approved: StoreKit reports
    /// it through `updates`.
    func approve() {
        let approved = transaction(token: SyncServiceStub.accountToken)
        let continuation = lock.withLock { () -> AsyncStream<AppStoreTransaction>.Continuation? in
            held = AppStoreEntitlement(transaction: approved, willAutoRenew: true)
            return reporting
        }
        continuation?.yield(approved)
    }
}

/// Sign in with Apple in a debug run: a result whose token names the nonce
/// hash it was given, or the failure it was told.
struct StubAppleSignIn: AppleIDSignIn {
    var failure: AppleSignInFailure?

    func signIn(nonce: String) async throws(AppleSignInFailure) -> AppleIDResult {
        if let failure { throw failure }
        return AppleIDResult(identityToken: Self.token(for: nonce), authorizationCode: "code-stub")
    }

    static func token(for nonce: String) -> String { "header.\(nonce).signature" }
}

/// A server in the process that keeps the contract's reader session and
/// feeds: it checks each sign-in's nonce against its token as the server
/// does, hands out sessions, takes the feed list, and serves one article
/// for `SyncServiceStub.feed` once that feed is on the list.
final class StubSyncServer: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: Set<String> = []
    private var issued = 0
    private var feeds: [String] = []
    /// The sealed places, by ID: the envelope (nil once deleted) and the
    /// change number that is its tag and its place in the list.
    private var places: [String: (sealed: Data?, seq: Int)] = [:]
    private var placeSeq = 0
    private var _deleted = 0
    private var _requests: [String] = []
    private var required: Bool
    private var active = false
    private var expiresAt: Date?

    init(subscription: SyncServiceStub.Subscription = .notRequired) {
        required = subscription == .required || subscription == .lapsed
        expiresAt = subscription == .lapsed ? Date().addingTimeInterval(-86_400) : nil
    }
    /// When set, every request after it fails as unreachable.
    var offline: Bool {
        get { lock.withLock { _offline } }
        set { lock.withLock { _offline = newValue } }
    }
    private var _offline = false

    /// Each request as "METHOD /path", oldest first.
    var requests: [String] { lock.withLock { _requests } }
    /// The same without the place requests, which run beside the rest.
    var requestsButPlaces: [String] { requests.filter { !$0.hasSuffix(SyncServiceContract.Path.places) } }
    var deleted: Int { lock.withLock { _deleted } }
    var feedList: [String] { lock.withLock { feeds } }
    /// The signed transactions handed over, oldest first.
    var purchases: [String] { lock.withLock { _purchases } }
    private var _purchases: [String] = []

    /// The one article the stand-in serves, stored a minute before `now`,
    /// so the retention window keeps it.
    static func article(now: Date = Date()) -> Served {
        let at = now.addingTimeInterval(-60)
        let item = Item(sourceID: SyncServiceStub.feed, remoteID: "https://example.com/served", kind: .article,
                        mergeKey: "https://example.com/served", authorName: "Example", authorHandle: "example.com",
                        title: "Served by Influx Premium", body: "An article Influx Premium served.", url: "https://example.com/served",
                        publishedAt: at, fetchedAt: at)
        return Served(item: item, feed: SyncServiceStub.feed, arrivedAt: at)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (status, body) = try answer(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        return (body, response)
    }

    func send(_ request: URLRequest, upTo limit: Int, at address: [UInt8]) async throws -> (Data, HTTPURLResponse) {
        try await send(request)
    }

    func send(_ request: URLRequest, followingRedirectsOnlyTo allowed: @escaping @Sendable (URL) -> Bool) async throws -> (Data, HTTPURLResponse) {
        try await send(request)
    }

    func sendRefusingRedirects(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await send(request)
    }

    private func subscriptionBody() throws -> Data {
        try SyncServiceCoding.encoder().encode(SyncSubscription(accountToken: SyncServiceStub.accountToken.uuidString.lowercased(),
                                                                required: required, active: active, expiresAt: expiresAt))
    }

    private static func error(_ status: Int, _ code: String) -> (Int, Data) {
        (status, Data(#"{"error":"\#(code)"}"#.utf8))
    }

    private func answer(_ request: URLRequest) throws -> (Int, Data) {
        try lock.withLock {
            let method = request.httpMethod ?? "GET"
            let path = request.url?.path ?? ""
            _requests.append("\(method) \(path)")
            if _offline { throw ConnectorError.offline }
            let bearer = request.value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst("Bearer ".count)) }
            if !(method == "POST" && [SyncServiceContract.Path.session, SyncServiceContract.Path.keychain].contains(path)) {
                guard let bearer, sessions.contains(bearer) else { return Self.error(401, "unauthorized") }
            }
            // As the server does: the feed routes serve only a reader whose
            // subscription is active, where one is required.
            if required, !active, [SyncServiceContract.Path.feeds, SyncServiceContract.Path.articles, SyncServiceContract.Path.places].contains(path) {
                return Self.error(403, "subscription_required")
            }
            switch (method, path) {
            case ("PUT", SyncServiceContract.Path.keychain):
                let invitation = KeychainInvitation(user: "fixture", grant: String(repeating: "a", count: 43))
                return (200, try SyncServiceCoding.encoder().encode(invitation))
            case ("POST", SyncServiceContract.Path.keychain):
                let invitation = try SyncServiceCoding.decoder().decode(KeychainInvitation.self, from: request.httpBody ?? Data())
                guard invitation.user == "fixture", !sessions.isEmpty else { return Self.error(401, "unauthorized") }
                issued += 1
                let token = "stub-session-\(issued)"
                sessions.insert(token)
                return (200, try SyncServiceCoding.encoder().encode(SessionResponse(session: token, reader: SyncReader(id: "reader-stub"))))
            case ("POST", SyncServiceContract.Path.session):
                let body = try SyncServiceCoding.decoder().decode(SessionRequest.self, from: request.httpBody ?? Data())
                guard body.identityToken == StubAppleSignIn.token(for: SyncServiceNonce.hash(body.nonce)) else {
                    return Self.error(401, "unauthorized")
                }
                issued += 1
                let token = "stub-session-\(issued)"
                sessions.insert(token)
                return (200, try SyncServiceCoding.encoder().encode(SessionResponse(session: token, reader: SyncReader(id: "reader-stub"))))
            case ("DELETE", SyncServiceContract.Path.session):
                if let bearer { sessions.remove(bearer) }
                return (204, Data())
            case ("DELETE", SyncServiceContract.Path.reader):
                if let body = request.httpBody, !body.isEmpty {
                    let deletion = try SyncServiceCoding.decoder().decode(ReaderDeletion.self, from: body)
                    guard deletion.identityToken == StubAppleSignIn.token(for: SyncServiceNonce.hash(deletion.nonce)) else {
                        return Self.error(401, "unauthorized")
                    }
                }
                sessions.removeAll()
                feeds = []
                places = [:]
                _deleted += 1
                return (204, Data())
            case ("PUT", SyncServiceContract.Path.feeds):
                feeds = try SyncServiceCoding.decoder().decode(FeedList.self, from: request.httpBody ?? Data()).feeds
                return (204, Data())
            case ("GET", SyncServiceContract.Path.subscription):
                return (200, try subscriptionBody())
            case ("POST", SyncServiceContract.Path.subscription):
                let purchase = try SyncServiceCoding.decoder().decode(PurchaseRequest.self, from: request.httpBody ?? Data())
                _purchases.append(purchase.signedTransaction)
                let parts = purchase.signedTransaction.split(separator: ".")
                guard parts.count == 3, parts[0] == "stub", parts[1] == SyncServiceStub.accountToken.uuidString.lowercased() else {
                    return Self.error(403, "purchase_refused")
                }
                active = true
                expiresAt = Date().addingTimeInterval(30 * 86_400)
                return (200, try subscriptionBody())
            case ("GET", SyncServiceContract.Path.articles):
                let after = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "after" }?.value
                let served = feeds.contains(SyncServiceStub.feed) && after == nil ? [Self.article()] : []
                let page = InfluxKit.ArticlePage(articles: served, next: served.isEmpty ? (after ?? "seq:0") : "seq:1")
                return (200, try SyncServiceCoding.encoder().encode(page))
            case ("PUT", SyncServiceContract.Path.places):
                let changes = try SyncServiceCoding.decoder().decode(SealedPlaceChanges.self, from: request.httpBody ?? Data())
                return (200, try SyncServiceCoding.encoder().encode(apply(changes)))
            case ("GET", SyncServiceContract.Path.places):
                let after = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?
                    .first { $0.name == "after" }?.value.flatMap(Int.init) ?? 0
                let changed = places.filter { $0.value.seq > after }.sorted { $0.value.seq < $1.value.seq }
                let page = SealedPlacePage(
                    places: changed.compactMap { id, place in place.sealed.map { SealedPlace(id: id, sealed: $0, tag: String(place.seq)) } },
                    deleted: changed.filter { $0.value.sealed == nil }.map(\.key),
                    next: String(changed.last?.value.seq ?? after))
                return (200, try SyncServiceCoding.encoder().encode(page))
            default:
                return Self.error(404, "not_found")
            }
        }
    }

    /// Saves and deletes places by the contract's tag rules.
    private func apply(_ changes: SealedPlaceChanges) -> SealedPlaceResult {
        var result = SealedPlaceResult()
        for save in changes.save {
            let held = places[save.id]
            if let tag = save.tag {
                guard let held, let sealed = held.sealed else {
                    result.unknown.append(save.id)
                    continue
                }
                guard tag == String(held.seq) else {
                    result.conflicts.append(SealedPlace(id: save.id, sealed: sealed, tag: String(held.seq)))
                    continue
                }
            } else if let held, let sealed = held.sealed {
                result.conflicts.append(SealedPlace(id: save.id, sealed: sealed, tag: String(held.seq)))
                continue
            }
            placeSeq += 1
            places[save.id] = (save.sealed, placeSeq)
            result.saved.append(.init(id: save.id, tag: String(placeSeq)))
        }
        for id in changes.delete {
            if places[id]?.sealed != nil {
                placeSeq += 1
                places[id] = (nil, placeSeq)
            }
            result.deleted.append(id)
        }
        return result
    }

    /// How many places the stand-in holds, deleted ones left out.
    var placeCount: Int { lock.withLock { places.values.filter { $0.sealed != nil }.count } }
}
#endif
