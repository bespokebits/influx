import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import InfluxKit

// Buying Influx Sync and handing purchases to the server (ADR 0051), against
// a fake App Store and a server that keeps the contract's subscription.

/// The App Store in a test: one product, the purchase it is told to give,
/// the entitlement it holds, and the transactions it reports.
final class FakeAppStore: AppStoreSubscriptions, @unchecked Sendable {
    static let productID = "com.example.influx.sync.monthly"
    static let product = SubscriptionProduct(id: productID, displayName: "Influx Premium", displayPrice: "$3", period: SubscriptionPeriod(1, .month))
    /// The same product for an account that hasn't had the free trial.
    static let trialProduct = SubscriptionProduct(id: productID, displayName: "Influx Premium", displayPrice: "$3",
                                                  period: SubscriptionPeriod(1, .month), freeTrial: SubscriptionPeriod(1, .month))

    private let lock = NSLock()
    private var _product: SubscriptionProduct? = FakeAppStore.product
    private var _purchase: Result<AppStorePurchaseResult, AppStoreFailure>?
    private var _entitlement: AppStoreEntitlement?
    private var _restoreFailure: AppStoreFailure?
    private var _restoreGives: AppStoreEntitlement?
    private var _finished: [UInt64] = []
    private var _tokens: [UUID] = []
    private var _calls = 0
    private var continuation: AsyncStream<AppStoreTransaction>.Continuation?
    private var next: UInt64 = 1

    var finished: [UInt64] { lock.withLock { _finished } }
    /// The token each purchase carried.
    var tokens: [UUID] { lock.withLock { _tokens } }
    /// How many times anything was asked of the App Store.
    var calls: Int { lock.withLock { _calls } }
    var product: SubscriptionProduct? {
        get { lock.withLock { _product } }
        set { lock.withLock { _product = newValue } }
    }
    var entitlement: AppStoreEntitlement? {
        get { lock.withLock { _entitlement } }
        set { lock.withLock { _entitlement = newValue } }
    }
    /// What the next purchase gives; by default a purchase with the token.
    func purchaseGives(_ result: Result<AppStorePurchaseResult, AppStoreFailure>?) { lock.withLock { _purchase = result } }
    func restore(failing failure: AppStoreFailure?, gives entitlement: AppStoreEntitlement? = nil) {
        lock.withLock {
            _restoreFailure = failure
            _restoreGives = entitlement
        }
    }

    /// A transaction as StoreKit would sign it: the token is in the signed
    /// text, as the server reads it.
    func transaction(token: UUID?, purchased: Date, expires: Date?, revoked: Date? = nil, original: UInt64? = nil,
                     isFreeTrial: Bool = false) -> AppStoreTransaction {
        let id = lock.withLock { () -> UInt64 in
            defer { next += 1 }
            return next
        }
        return AppStoreTransaction(id: id, originalID: original ?? id, productID: Self.productID,
                                   signedTransaction: "h.\(token?.uuidString.lowercased() ?? "none").\(id)\(revoked == nil ? "" : "r")",
                                   appAccountToken: token, purchasedAt: purchased, expiresAt: expires, revokedAt: revoked, isFreeTrial: isFreeTrial)
    }

    /// StoreKit reports `transaction` (`Transaction.updates`).
    func report(_ transaction: AppStoreTransaction) {
        lock.withLock { continuation }?.yield(transaction)
    }

    func product(id: String) async throws(AppStoreFailure) -> SubscriptionProduct? {
        lock.withLock {
            _calls += 1
            return id == Self.productID ? _product : nil
        }
    }

    func purchase(id: String, accountToken: UUID) async throws(AppStoreFailure) -> AppStorePurchaseResult {
        let (given, isFreeTrial) = lock.withLock { () -> (Result<AppStorePurchaseResult, AppStoreFailure>?, Bool) in
            _calls += 1
            _tokens.append(accountToken)
            return (_purchase, _product?.freeTrial != nil)
        }
        if let given { return try given.get() }
        let bought = transaction(token: accountToken, purchased: SyncServicePurchasesTests.t0,
                                 expires: SyncServicePurchasesTests.t0.addingTimeInterval(30 * 86_400), isFreeTrial: isFreeTrial)
        // The trial is used now, so the App Store stops offering it.
        lock.withLock { _product?.freeTrial = nil }
        entitlement = AppStoreEntitlement(transaction: bought, willAutoRenew: true)
        return .purchased(bought)
    }

    func entitlement(id: String) async -> AppStoreEntitlement? {
        lock.withLock {
            _calls += 1
            return _entitlement
        }
    }

    func restore() async throws(AppStoreFailure) {
        let failure = lock.withLock { () -> AppStoreFailure? in
            _calls += 1
            if let gives = _restoreGives { _entitlement = gives }
            return _restoreFailure
        }
        if let failure { throw failure }
    }

    func finish(_ transaction: AppStoreTransaction) async {
        lock.withLock { _finished.append(transaction.id) }
    }

    func updates(id: String) -> AsyncStream<AppStoreTransaction> {
        let (stream, continuation) = AsyncStream<AppStoreTransaction>.makeStream()
        lock.withLock { self.continuation = continuation }
        return stream
    }
}

/// A server that keeps the contract's subscription: it takes a purchase
/// whose signed text carries its reader's token, and refuses any other.
final class FakeSubscriptionServer: @unchecked Sendable {
    static let token = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    private let lock = NSLock()
    private var _required = true
    private var _active = false
    private var _expiresAt: Date?
    private var _token = FakeSubscriptionServer.token.uuidString.lowercased()
    private var _offline = false
    private var _status: Int?
    private var _posts: [String] = []
    private var _gets = 0
    private var _served = SyncServicePurchasesTests.t0.addingTimeInterval(30 * 86_400)

    /// The server knows the reader has paid until `end`, and answers the
    /// next purchase with that end.
    func served(until end: Date) {
        lock.withLock {
            _served = end
            _active = true
            _expiresAt = end
        }
    }

    var required: Bool {
        get { lock.withLock { _required } }
        set { lock.withLock { _required = newValue } }
    }
    var active: Bool {
        get { lock.withLock { _active } }
        set { lock.withLock { _active = newValue } }
    }
    var expiresAt: Date? {
        get { lock.withLock { _expiresAt } }
        set { lock.withLock { _expiresAt = newValue } }
    }
    var token: String {
        get { lock.withLock { _token } }
        set { lock.withLock { _token = newValue } }
    }
    /// While true, nothing reaches the server.
    var offline: Bool {
        get { lock.withLock { _offline } }
        set { lock.withLock { _offline = newValue } }
    }
    /// When set, every request is answered with this status.
    var status: Int? {
        get { lock.withLock { _status } }
        set { lock.withLock { _status = newValue } }
    }
    /// The signed transactions handed over, oldest first.
    var posts: [String] { lock.withLock { _posts } }
    var gets: Int { lock.withLock { _gets } }

    func http(pause: (@Sendable (URLRequest, FakeHTTPClient.Phase) async -> Void)? = nil) -> FakeHTTPClient {
        FakeHTTPClient(pause: pause) { [self] request in try answer(request) }
    }

    private func body() throws -> FakeHTTPClient.Response {
        let subscription = SyncSubscription(accountToken: _token, required: _required, active: _active, expiresAt: _expiresAt)
        return .init(status: 200, headers: ["Content-Type": "application/json"], body: try SyncServiceCoding.encoder().encode(subscription))
    }

    private func answer(_ request: URLRequest) throws -> FakeHTTPClient.Response {
        try lock.withLock {
            if _offline { throw ConnectorError.offline }
            if let status = _status { return .init(status: status, text: #"{"error":"x"}"#) }
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer \(FakeSyncSessions.session.token)" else {
                return .init(status: 401, text: #"{"error":"unauthorized"}"#)
            }
            switch request.httpMethod ?? "GET" {
            case "GET":
                _gets += 1
                return try body()
            case "POST":
                let sent = try SyncServiceCoding.decoder().decode(PurchaseRequest.self, from: request.httpBody ?? Data())
                _posts.append(sent.signedTransaction)
                let parts = sent.signedTransaction.split(separator: ".")
                guard parts.count == 3, parts[1] == _token else { return .init(status: 403, text: #"{"error":"purchase_refused"}"#) }
                if parts[2].hasSuffix("r") {
                    _active = false
                } else {
                    _active = true
                    _expiresAt = _served
                }
                return try body()
            default:
                return .init(status: 404, text: #"{"error":"not_found"}"#)
            }
        }
    }
}

/// A sleep a test lets go of: each call waits until the test releases it.
final class HeldSleeps: @unchecked Sendable {
    private let lock = NSLock()
    private var _asked: [Duration] = []
    private var waiters: [CheckedContinuation<Void, any Error>] = []

    var asked: [Duration] { lock.withLock { _asked } }

    var sleep: @Sendable (Duration) async throws -> Void {
        { [self] duration in
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    _asked.append(duration)
                    waiters.append(continuation)
                }
            }
        }
    }

    /// Ends every sleep under way.
    func release() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
            defer { waiters = [] }
            return waiters
        }
        for waiter in waiting { waiter.resume() }
    }
}

@Suite struct SyncServicePurchasesTests {
    static let t0 = Date(timeIntervalSince1970: 1_793_000_000)
    static let device = "iPhone"

    struct Rig {
        let server = FakeSubscriptionServer()
        let store = FakeAppStore()
        let sessions = FakeSyncSessions()
        let sleeps = HeldSleeps()
        let purchases: SyncServicePurchases
        let http: FakeHTTPClient

        init(pendingApproval: PendingApproval = .inMemory(), requiresPurchase: Bool = false,
             pause: (@Sendable (URLRequest, FakeHTTPClient.Phase) async -> Void)? = nil) {
            http = server.http(pause: pause)
            purchases = Self.purchases(http: http, store: store, sessions: sessions, sleeps: sleeps, pendingApproval: pendingApproval,
                                       requiresPurchase: requiresPurchase)
        }

        /// Another run of the app: a new actor over the same App Store,
        /// server and disk.
        func relaunched(pendingApproval: PendingApproval, at now: Date = SyncServicePurchasesTests.t0) -> SyncServicePurchases {
            Self.purchases(http: http, store: store, sessions: sessions, sleeps: sleeps, pendingApproval: pendingApproval, now: now)
        }

        private static func purchases(http: FakeHTTPClient, store: FakeAppStore, sessions: FakeSyncSessions,
                                      sleeps: HeldSleeps, pendingApproval: PendingApproval, requiresPurchase: Bool = false,
                                      now: Date = SyncServicePurchasesTests.t0) -> SyncServicePurchases {
            let client = SyncServiceClient(server: FakeSyncServer.origin, sessions: sessions, http: http)
            return SyncServicePurchases(productID: FakeAppStore.productID,
                                        subscription: SyncServiceSubscription(client: client, requiresPurchase: requiresPurchase,
                                                                              now: { SyncServicePurchasesTests.t0 }),
                                        store: store, pendingApproval: pendingApproval, now: { now }, sleep: sleeps.sleep)
        }

        func panel(links: Bool = true) async -> SubscriptionPanel? {
            SubscriptionPanel.make(await purchases.status, links: links, device: SyncServicePurchasesTests.device,
                                   date: { $0 == SyncServicePurchasesTests.t0 ? "the day" : "\(Int($0.timeIntervalSince1970))" })
        }
    }

    /// Polls `condition` until it holds, for at most two seconds.
    static func eventually(_ condition: () async -> Bool) async {
        for _ in 0..<400 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out")
    }

    // MARK: Reading

    /// Before signing in, Settings names the price; a sign-out forgets the
    /// rest but not that.
    @Test func thePriceIsReadBeforeSigningIn() async {
        let rig = Rig()
        rig.store.product = FakeAppStore.trialProduct
        rig.sessions.set(nil)
        await rig.purchases.refresh()
        #expect(SubscriptionPanel.cost(await rig.purchases.status) == nil)
        #expect(rig.store.calls == 0)
        await rig.purchases.readOffer()
        #expect(SubscriptionPanel.cost(await rig.purchases.status) == "First month free, then $3 a month")
        #expect(await rig.panel() == nil)
        await rig.purchases.refresh()
        #expect(SubscriptionPanel.cost(await rig.purchases.status) == "First month free, then $3 a month")
        #expect(rig.server.gets == 0)
    }

    /// The plan is sold, and a purchase tried from TestFlight, before the
    /// server requires it.
    @Test func aServerThatServesEveryReaderStillTakesAPurchase() async throws {
        let rig = Rig()
        rig.server.required = false
        await rig.purchases.refresh()
        #expect(await rig.panel()?.actions == [.subscribe, .restore])
        #expect(await rig.panel(links: false)?.actions == [.restore])
        #expect(await rig.purchases.subscribe() == .served)
        #expect(rig.server.posts.count == 1)
        #expect(await rig.purchases.status.subscription?.active == true)
        #expect(await rig.panel()?.actions == [.manage])
    }

    /// Being served says nothing of a purchase waiting for approval when
    /// the server serves everyone.
    @Test func aPurchaseWaitsForApprovalOnAServerThatServesEveryReader() async throws {
        let disk = PendingApproval.inMemory()
        let rig = Rig(pendingApproval: disk)
        rig.server.required = false
        rig.store.purchaseGives(.success(.pending))
        #expect(await rig.purchases.subscribe() == .notBought)
        let next = rig.relaunched(pendingApproval: disk)
        await next.refresh()
        #expect(await next.status.waitingForApproval)
        #expect(await next.status.approvedAndServed == 0)

        let approved = rig.store.transaction(token: FakeSubscriptionServer.token, purchased: Self.t0, expires: Self.t0.addingTimeInterval(86_400))
        rig.store.entitlement = AppStoreEntitlement(transaction: approved, willAutoRenew: true)
        await next.refresh()
        #expect(rig.server.posts == [approved.signedTransaction])
        #expect(await next.status.approvedAndServed == 1)
        #expect(await !next.status.waitingForApproval)
    }

    @Test func aReaderWhoNeverSubscribedSeesTheOfferWithSubscribe() async throws {
        let rig = Rig()
        await rig.purchases.refresh()
        let panel = try #require(await rig.panel())
        #expect(panel.lines.isEmpty)
        #expect(panel.offer == SubscriptionPanel.Offer(title: "Influx Premium", terms: "$3 a month. Renews monthly until you cancel."))
        #expect(panel.actions == [.subscribe, .restore])
        // Without both links there is no Subscribe.
        #expect(await rig.panel(links: false)?.actions == [.restore])
    }

    @Test func anActiveSubscriptionSaysUntilWhenAndWhetherItRenews() async throws {
        let rig = Rig()
        rig.server.active = true
        rig.server.expiresAt = Self.t0
        let held = rig.store.transaction(token: FakeSubscriptionServer.token, purchased: Self.t0.addingTimeInterval(-86_400), expires: Self.t0)
        rig.store.entitlement = AppStoreEntitlement(transaction: held, willAutoRenew: false)
        await rig.purchases.refresh()
        #expect(await rig.panel() == SubscriptionPanel(lines: ["Your subscription ends the day. It won’t renew."], actions: [.manage]))
        // The server already knows this period: nothing is handed over.
        #expect(rig.server.posts.isEmpty)
        rig.store.entitlement?.willAutoRenew = true
        await rig.purchases.refresh()
        #expect(await rig.panel()?.lines == ["$3 a month. Renews the day."])
        // The App Store not reached: no price, but still the date.
        rig.store.product = nil
        await rig.purchases.refresh()
        #expect(await rig.panel() == SubscriptionPanel(lines: ["Renews the day."], actions: [.manage]))
    }

    @Test func aServerNotReachedSaysSoAndOffersToTryAgain() async {
        let rig = Rig()
        rig.server.offline = true
        await rig.purchases.refresh()
        #expect(await rig.panel() == SubscriptionPanel(lines: [SubscriptionPanel.unreachable], actions: [.tryAgain]))
    }

    @Test(arguments: [false, true])
    func storeRetriesAnOfflineLaunchWithoutOpeningSettings(foreground: Bool) async throws {
        let rig = Rig(requiresPurchase: true)
        let access = rig.purchases.subscription
        let feeds = SyncServiceFeeds(store: try InfluxStore.inMemory(), client: access.client, subscription: access)
        rig.server.active = true
        rig.server.offline = true
        await rig.purchases.start()
        #expect(try await !feeds.isOn())
        await Self.eventually { rig.sleeps.asked == [.seconds(30)] }
        rig.server.offline = false
        if foreground { await rig.purchases.cameOnScreen() }
        rig.sleeps.release()
        await Self.eventually { await rig.purchases.status.subscription?.active == true }
        #expect(try await feeds.isOn())
        #expect(rig.server.gets == 1)
        #expect(rig.server.posts.isEmpty)
        await rig.purchases.stop()
    }

    @Test func storeRetryDoesNotGrantAccessForAnInactiveSubscription() async {
        let rig = Rig(requiresPurchase: true)
        rig.server.status = 503
        await rig.purchases.start()
        await Self.eventually { rig.sleeps.asked == [.seconds(30)] }
        rig.server.status = nil
        rig.sleeps.release()
        await Self.eventually { await rig.purchases.status.subscription?.active == false }
        await rig.purchases.cameOnScreen()
        #expect(await !rig.purchases.subscription.allowsServedFeeds())
        #expect(rig.server.gets == 1)
        await rig.purchases.stop()
    }

    @Test func aProductTheAppStoreDoesntHaveOffersNothingToBuy() async {
        let rig = Rig()
        rig.store.product = nil
        await rig.purchases.refresh()
        #expect(await rig.panel() == SubscriptionPanel(lines: [SubscriptionPanel.required, SubscriptionPanel.unavailable], actions: [.restore]))
    }

    @Test func aTokenThatIsntAUUIDOffersNothingToBuy() async {
        let rig = Rig()
        rig.server.token = "not-a-uuid"
        await rig.purchases.refresh()
        #expect(await rig.panel() == SubscriptionPanel(lines: [SubscriptionPanel.required, SubscriptionPanel.noToken], actions: [.tryAgain]))
        #expect(await rig.purchases.subscribe() == .notBought)
        #expect(rig.store.tokens.isEmpty)
    }

    // MARK: The free trial

    /// Trial, first paid month, cancel, expiry, and restore after paying
    /// again on another device: what the reader reads at each step.
    @Test func theTrialTurnsIntoAPaidMonthThenEnds() async throws {
        let rig = Rig()
        let month: TimeInterval = 30 * 86_400
        let trialEnds = Self.t0.addingTimeInterval(month), paidEnds = Self.t0.addingTimeInterval(2 * month)
        func text(_ date: Date) -> String { "\(Int(date.timeIntervalSince1970))" }
        rig.store.product = FakeAppStore.trialProduct
        await rig.purchases.start()

        #expect(await rig.purchases.subscribe() == .served)
        await rig.purchases.refresh()
        #expect(await rig.panel() == SubscriptionPanel(lines: ["Free until \(text(trialEnds)). Then $3 a month."], actions: [.manage]))

        // Cancelled during the trial: it runs to its end, and costs nothing.
        rig.store.entitlement?.willAutoRenew = false
        await rig.purchases.refresh()
        #expect(await rig.panel()?.lines == ["Free until \(text(trialEnds)). It won’t renew."])
        rig.store.entitlement?.willAutoRenew = true

        // The first paid month. The server hears of it before this device's
        // entitlement moves on, and the trial's words stop at once.
        let paid = rig.store.transaction(token: FakeSubscriptionServer.token, purchased: trialEnds, expires: paidEnds, original: 1)
        rig.server.served(until: paidEnds)
        await rig.purchases.refresh()
        #expect(await rig.panel()?.lines == ["$3 a month. Renews \(text(paidEnds))."])
        rig.store.entitlement = AppStoreEntitlement(transaction: paid, willAutoRenew: true)
        rig.store.report(paid)
        await Self.eventually { rig.store.finished.contains(paid.id) }
        await rig.purchases.refresh()
        #expect(await rig.panel()?.lines == ["$3 a month. Renews \(text(paidEnds))."])

        // Cancelled, then over: the offer is the price alone.
        rig.store.entitlement?.willAutoRenew = false
        await rig.purchases.refresh()
        #expect(await rig.panel()?.lines == ["Your subscription ends \(text(paidEnds)). It won’t renew."])
        rig.store.entitlement = nil
        rig.server.active = false
        await rig.purchases.refresh()
        let ended = try #require(await rig.panel())
        #expect(ended.lines == ["Your subscription ended \(text(paidEnds)). Influx still syncs through iCloud."])
        #expect(ended.offer?.terms == "$3 a month. Renews monthly until you cancel.")
        #expect(ended.actions == [.subscribeAgain, .restore])

        // Paid again elsewhere, and restored here.
        let again = rig.store.transaction(token: FakeSubscriptionServer.token, purchased: paidEnds, expires: paidEnds.addingTimeInterval(month), original: 1)
        rig.store.restore(failing: nil, gives: AppStoreEntitlement(transaction: again, willAutoRenew: true))
        rig.server.served(until: paidEnds.addingTimeInterval(month))
        rig.server.active = false
        await rig.purchases.restore()
        #expect(rig.server.posts.last == again.signedTransaction)
        #expect(await rig.panel() == SubscriptionPanel(lines: ["$3 a month. Renews \(text(paidEnds.addingTimeInterval(month)))."], actions: [.manage]))
        await rig.purchases.stop()
    }

    /// The offer is read again each time, so a trial used on another
    /// device isn't offered here.
    @Test func aTrialUsedElsewhereIsNoLongerOffered() async throws {
        let rig = Rig()
        rig.store.product = FakeAppStore.trialProduct
        await rig.purchases.refresh()
        let panel = try #require(await rig.panel())
        #expect(panel.offer?.terms == "First month free, then $3 a month. Renews monthly until you cancel.")
        #expect(panel.actions == [.startTrial, .restore])
        #expect(await rig.panel(links: false)?.actions == [.restore])
        rig.store.product = FakeAppStore.product
        await rig.purchases.refresh()
        #expect(await rig.panel()?.actions == [.subscribe, .restore])
    }

    @Test func otherPeriodsReadAsSentences() {
        func terms(_ period: SubscriptionPeriod, trial: SubscriptionPeriod?) -> String {
            SubscriptionPanel.terms(SubscriptionProduct(id: "x", displayName: "x", displayPrice: "$10", period: period, freeTrial: trial))
        }
        #expect(terms(SubscriptionPeriod(1, .year), trial: SubscriptionPeriod(2, .week)) == "First 2 weeks free, then $10 a year. Renews yearly until you cancel.")
        #expect(terms(SubscriptionPeriod(3, .month), trial: nil) == "$10 every 3 months. Renews automatically until you cancel.")
    }

    // MARK: Subscribing

    @Test func aPurchaseCarriesTheReadersTokenAndGoesToTheServer() async throws {
        let rig = Rig()
        await rig.purchases.refresh()
        #expect(await rig.purchases.subscribe() == .served)
        #expect(rig.store.tokens == [FakeSubscriptionServer.token])
        let bought = try #require(rig.store.entitlement?.transaction)
        #expect(rig.server.posts == [bought.signedTransaction])
        // Finished only once the server took it.
        #expect(rig.store.finished == [bought.id])
        #expect(await rig.purchases.subscription.allowsServedFeeds())
        let panel = try #require(await rig.panel())
        #expect(panel.actions == [.manage])
        // What was just bought renews, before StoreKit's entitlements say so.
        #expect(panel.lines.first?.hasPrefix("$3 a month. Renews ") == true)
        // Subscribe turns the feeds on itself; only an approval counts here.
        #expect(await rig.purchases.status.approvedAndServed == 0)
    }

    @Test func aPurchaseWaitingForApprovalSaysSoAndArrivesLater() async throws {
        let rig = Rig()
        await rig.purchases.start()
        rig.store.purchaseGives(.success(.pending))
        #expect(await rig.purchases.subscribe() == .notBought)
        #expect(await rig.panel() == SubscriptionPanel(lines: [SubscriptionPanel.required, SubscriptionPanel.waitingForApproval], actions: [.restore]))

        // Approved: StoreKit reports it, and it goes to the server.
        let approved = rig.store.transaction(token: FakeSubscriptionServer.token, purchased: Self.t0, expires: Self.t0.addingTimeInterval(86_400))
        rig.store.report(approved)
        await Self.eventually { rig.store.finished == [approved.id] }
        #expect(rig.server.posts == [approved.signedTransaction])
        #expect(await rig.purchases.status.subscription?.active == true)
        // The app turns the feeds on for it, as Subscribe does.
        #expect(await rig.purchases.status.approvedAndServed == 1)
        await rig.purchases.stop()
    }

    enum ApprovalOrder { case entitlementFirst, updateFirst, together }

    @Test(arguments: [ApprovalOrder.entitlementFirst, .updateFirst, .together])
    func oneApprovalSeenThroughBothPathsIsSubmittedOnce(_ order: ApprovalOrder) async {
        let gate = AsyncStream<Void>.makeStream()
        let rig = Rig { request, phase in
            if order == .together, phase == .beforeSend, request.httpMethod == "POST" {
                for await _ in gate.stream { break }
            }
        }
        rig.store.purchaseGives(.success(.pending))
        #expect(await rig.purchases.subscribe() == .notBought)
        let approved = rig.store.transaction(token: FakeSubscriptionServer.token, purchased: Self.t0,
                                             expires: Self.t0.addingTimeInterval(86_400))
        // The same approval appears in current entitlements and in updates.
        // Call the listener's handler directly so we know when both have run.
        rig.store.entitlement = AppStoreEntitlement(transaction: approved, willAutoRenew: true)
        switch order {
        case .entitlementFirst:
            await rig.purchases.refresh()
            await rig.purchases.received(approved)
        case .updateFirst:
            await rig.purchases.received(approved)
            await rig.purchases.refresh()
        case .together:
            // Keep the update's POST in flight while the entitlement read
            // finds the same approval and a server that hasn't taken it yet.
            async let update: Void = rig.purchases.received(approved)
            await Self.eventually { rig.http.requests.contains { $0.httpMethod == "POST" } }
            async let refresh: Void = rig.purchases.refresh()
            await Self.eventually { await rig.purchases.status.entitlement?.transaction == approved }
            gate.continuation.finish()
            _ = await (update, refresh)
        }
        #expect(rig.store.tokens.count == 1)
        #expect(rig.server.posts == [approved.signedTransaction])
        #expect(rig.store.finished == [approved.id])
        #expect(await rig.purchases.status.approvedAndServed == 1)
        #expect(await rig.purchases.status.subscription?.active == true)
    }

    @Test func anUpdateForAPreviousPeriodDoesNotSubmitItAgain() async {
        let rig = Rig()
        let first = rig.store.transaction(token: FakeSubscriptionServer.token, purchased: Self.t0, expires: Self.t0.addingTimeInterval(86_400))
        rig.store.entitlement = AppStoreEntitlement(transaction: first, willAutoRenew: true)
        await rig.purchases.refresh()
        let renewal = rig.store.transaction(token: FakeSubscriptionServer.token, purchased: Self.t0.addingTimeInterval(86_400),
                                            expires: Self.t0.addingTimeInterval(172_800), original: first.id)
        await rig.purchases.received(renewal)
        await rig.purchases.received(first)
        #expect(rig.server.posts == [first.signedTransaction, renewal.signedTransaction])
        #expect(rig.store.finished == [first.id, renewal.id])
    }

    @Test func aRefusalAppliesOnlyToTheReaderWhoReceivedIt() async {
        let rig = Rig()
        let token = UUID()
        let other = rig.store.transaction(token: token, purchased: Self.t0, expires: Self.t0.addingTimeInterval(86_400))
        rig.store.entitlement = AppStoreEntitlement(transaction: other, willAutoRenew: true)
        await rig.purchases.refresh()
        await rig.purchases.received(other)
        #expect(rig.server.posts == [other.signedTransaction])
        #expect(rig.store.finished == [other.id])
        #expect(await rig.purchases.status.refused)
        rig.sessions.set(nil)
        await rig.purchases.refresh()
        rig.sessions.set(FakeSyncSessions.session)
        await rig.purchases.refresh()
        #expect(await rig.purchases.status.refused)
        #expect(rig.server.posts.count == 1)

        var next = FakeSyncSessions.session
        next.readerID = "other"
        rig.sessions.set(next)
        rig.server.token = token.uuidString.lowercased()
        await rig.purchases.refresh()
        #expect(rig.server.posts.count == 2)
        #expect(await rig.purchases.status.subscription?.active == true)
        #expect(await !rig.purchases.status.refused)
    }

    @Test(arguments: [false, true])
    func anOlderReadCannotUndoAnApprovalOrRefund(refund: Bool) async {
        let gate = AsyncStream<Void>.makeStream()
        let rig = Rig(requiresPurchase: true) { request, phase in
            if phase == .beforeReply, request.httpMethod == "GET" {
                for await _ in gate.stream { break }
            }
        }
        rig.server.active = refund
        async let read: Void = rig.purchases.refresh()
        await Self.eventually { rig.server.gets == 1 }
        let change = rig.store.transaction(token: FakeSubscriptionServer.token, purchased: Self.t0,
                                           expires: Self.t0.addingTimeInterval(86_400), revoked: refund ? Self.t0 : nil)
        await rig.purchases.received(change)
        gate.continuation.finish()
        await read
        #expect(rig.server.posts == [change.signedTransaction])
        #expect(await rig.purchases.status.subscription?.active == !refund)
        #expect(await rig.purchases.subscription.allowsServedFeeds() == !refund)
    }

    @Test(arguments: [false, true])
    func aLateAnswerForAnOldSessionDoesNotRequeueACompletedPurchase(sameReader: Bool) async {
        let gate = AsyncStream<Void>.makeStream()
        let rig = Rig { request, phase in
            if phase == .beforeReply, request.httpMethod == "POST", request.value(forHTTPHeaderField: "Authorization") == "Bearer old" {
                for await _ in gate.stream { break }
            }
        }
        rig.sessions.set(SyncServiceSession(token: "old", readerID: sameReader ? FakeSyncSessions.session.readerID : "other"))
        let change = rig.store.transaction(token: FakeSubscriptionServer.token, purchased: Self.t0, expires: Self.t0.addingTimeInterval(86_400))
        async let old: Void = rig.purchases.received(change)
        await Self.eventually { rig.http.requests.count == 1 }
        rig.sessions.set(FakeSyncSessions.session)
        rig.store.entitlement = AppStoreEntitlement(transaction: change, willAutoRenew: true)
        async let current: Void = rig.purchases.refresh()
        await Self.eventually { rig.store.finished == [change.id] }
        gate.continuation.finish()
        _ = await (old, current)
        #expect(await !rig.purchases.status.handOverWaiting)
        await rig.purchases.cameOnScreen()
        #expect(await !rig.purchases.status.handOverWaiting)
        #expect(rig.store.finished == [change.id])
    }

    @Test func aLateUpdateAfterSignOutDoesNotQueueAnAcceptedPurchase() async throws {
        let rig = Rig()
        #expect(await rig.purchases.subscribe() == .served)
        let bought = try #require(rig.store.entitlement?.transaction)
        rig.sessions.set(nil)
        await rig.purchases.refresh()
        await rig.purchases.received(bought)
        #expect(await !rig.purchases.status.handOverWaiting)
        #expect(await rig.purchases.status.subscription == nil)

        rig.sessions.set(FakeSyncSessions.session)
        await rig.purchases.refresh()
        #expect(await !rig.purchases.status.handOverWaiting)
        #expect(rig.server.posts == [bought.signedTransaction])
        // An explicit Restore still resends the entitlement.
        await rig.purchases.restore()
        #expect(rig.server.posts == [bought.signedTransaction, bought.signedTransaction])
    }

    @Test func anApprovalAfterTheAppQuitStillCounts() async throws {
        let disk = PendingApproval.inMemory()
        let rig = Rig(pendingApproval: disk)
        rig.store.purchaseGives(.success(.pending))
        #expect(await rig.purchases.subscribe() == .notBought)
        #expect(disk.read() == Self.t0)

        // The app quits; the approval arrives while it is closed, and the
        // next run finds it among the entitlements.
        let approved = rig.store.transaction(token: FakeSubscriptionServer.token, purchased: Self.t0, expires: Self.t0.addingTimeInterval(86_400))
        rig.store.entitlement = AppStoreEntitlement(transaction: approved, willAutoRenew: true)
        let next = rig.relaunched(pendingApproval: disk)
        await next.refresh()
        #expect(rig.server.posts == [approved.signedTransaction])
        #expect(await next.status.approvedAndServed == 1)
        #expect(disk.read() == nil)
        // Counted once.
        await next.refresh()
        #expect(await next.status.approvedAndServed == 1)
    }

    @Test func aRequestStillWaitingAfterARelaunchSaysSoForADay() async throws {
        let disk = PendingApproval.inMemory()
        let rig = Rig(pendingApproval: disk)
        rig.store.purchaseGives(.success(.pending))
        _ = await rig.purchases.subscribe()

        // Relaunched within the day, with nothing approved: still waiting.
        let soon = rig.relaunched(pendingApproval: disk, at: Self.t0.addingTimeInterval(3_600))
        await soon.refresh()
        let waiting = SubscriptionPanel(lines: [SubscriptionPanel.required, SubscriptionPanel.waitingForApproval], actions: [.restore])
        #expect(SubscriptionPanel.make(await soon.status, links: true, device: Self.device, date: { _ in "" }) == waiting)

        // A day on, Apple has dropped the request (StoreKit never says it
        // was declined): Subscribe again.
        let later = rig.relaunched(pendingApproval: disk, at: Self.t0.addingTimeInterval(SyncServicePurchases.approvalWindow + 1))
        await later.refresh()
        let panel = try #require(SubscriptionPanel.make(await later.status, links: true, device: Self.device, date: { _ in "" }))
        #expect(panel.actions == [.subscribe, .restore])
    }

    @Test func aCancelledOrFailedPurchaseBuysNothing() async {
        let rig = Rig()
        await rig.purchases.refresh()
        rig.store.purchaseGives(.success(.cancelled))
        #expect(await rig.purchases.subscribe() == .notBought)
        #expect(await rig.purchases.status.notice == nil)
        rig.store.purchaseGives(.failure(.notAllowed))
        #expect(await rig.purchases.subscribe() == .notBought)
        #expect(await rig.panel()?.lines.last == "This iPhone doesn’t allow purchases. Check Screen Time in Settings.")
        rig.store.purchaseGives(.success(.unverified))
        #expect(await rig.purchases.subscribe() == .notBought)
        #expect(await rig.purchases.status.notice == .unverified)
        #expect(rig.server.posts.isEmpty)
    }

    // MARK: When the server refuses or isn't reached

    @Test func aPurchaseForAnotherReaderIsRefusedAndTheSectionSaysSo() async throws {
        let rig = Rig()
        await rig.purchases.refresh()
        // The App Store holds a purchase made for another reader's token.
        let other = rig.store.transaction(token: UUID(), purchased: Self.t0, expires: Self.t0.addingTimeInterval(86_400))
        rig.store.entitlement = AppStoreEntitlement(transaction: other, willAutoRenew: true)
        await rig.purchases.refresh()
        #expect(rig.server.posts == [other.signedTransaction])
        // The server answered, so it is finished, and not tried again.
        #expect(rig.store.finished == [other.id])
        let panel = try #require(await rig.panel())
        #expect(panel.lines == [SubscriptionPanel.required, SubscriptionPanel.refused])
        // Buying again would only return the same subscription.
        #expect(panel.actions == [.restore, .manage])
        await rig.purchases.refresh()
        #expect(rig.server.posts.count == 1)
    }

    @Test func aPurchaseTheServerDidntGetIsTriedAgainAndFinishedOnlyThen() async throws {
        let rig = Rig()
        await rig.purchases.refresh()
        rig.server.offline = true
        #expect(await rig.purchases.subscribe() == .bought)
        #expect(rig.store.finished.isEmpty)
        #expect(await rig.panel() == SubscriptionPanel(lines: [SubscriptionPanel.paidWaiting], actions: [.tryAgain]))

        // Tried again after the first delay; still unreachable, so the next
        // wait is twice as long.
        await Self.eventually { rig.sleeps.asked.count == 1 }
        rig.sleeps.release()
        await Self.eventually { rig.sleeps.asked.count == 2 }
        #expect(rig.sleeps.asked == [.seconds(30), .seconds(60)])
        #expect(rig.store.finished.isEmpty)

        rig.server.offline = false
        rig.sleeps.release()
        await Self.eventually { !rig.store.finished.isEmpty }
        #expect(await rig.purchases.status.subscription?.active == true)
        #expect(await !rig.purchases.status.handOverWaiting)
    }

    @Test func comingOnScreenHandsAWaitingPurchaseOver() async {
        let rig = Rig()
        await rig.purchases.refresh()
        rig.server.status = 503
        #expect(await rig.purchases.subscribe() == .bought)
        rig.server.status = nil
        await rig.purchases.cameOnScreen()
        #expect(rig.store.finished.count == 1)
        #expect(await rig.purchases.status.subscription?.active == true)
    }

    @Test func aPurchaseMadeWhileSignedOutGoesWithTheNextSignIn() async {
        let rig = Rig()
        await rig.purchases.start()
        rig.sessions.set(nil)
        // Bought on another device while this one is signed out.
        let elsewhere = rig.store.transaction(token: FakeSubscriptionServer.token, purchased: Self.t0, expires: Self.t0.addingTimeInterval(86_400))
        rig.store.report(elsewhere)
        await Self.eventually { await rig.purchases.status.handOverWaiting }
        #expect(rig.server.posts.isEmpty && rig.store.finished.isEmpty)

        rig.sessions.set(FakeSyncSessions.session)
        await rig.purchases.refresh()
        #expect(rig.server.posts == [elsewhere.signedTransaction])
        #expect(rig.store.finished == [elsewhere.id])
        await rig.purchases.stop()
    }

    @Test func theRetryDelayDoublesToAnHour() {
        #expect(SyncServicePurchases.retryDelay(attempt: 1) == .seconds(30))
        #expect(SyncServicePurchases.retryDelay(attempt: 2) == .seconds(60))
        #expect(SyncServicePurchases.retryDelay(attempt: 7) == .seconds(1920))
        #expect(SyncServicePurchases.retryDelay(attempt: 8) == .seconds(3600))
        #expect(SyncServicePurchases.retryDelay(attempt: 50) == .seconds(3600))
    }

    // MARK: Renewals, refunds, other devices, restore

    @Test func anEntitlementTheServerDoesntKnowIsHandedOverAtStart() async {
        let rig = Rig()
        // Bought on another device, or the hand-over was lost with the app.
        let held = rig.store.transaction(token: FakeSubscriptionServer.token, purchased: Self.t0, expires: Self.t0.addingTimeInterval(86_400))
        rig.store.entitlement = AppStoreEntitlement(transaction: held, willAutoRenew: true)
        await rig.purchases.start()
        #expect(rig.server.posts == [held.signedTransaction])
        #expect(await rig.purchases.status.subscription?.serves == true)
        // Read again: the server has it, so it isn't sent again.
        await rig.purchases.refresh()
        #expect(rig.server.posts.count == 1)
        await rig.purchases.stop()
    }

    @Test func renewalsAndRefundsFromStoreKitReachTheServer() async {
        let rig = Rig()
        await rig.purchases.start()
        #expect(await rig.purchases.subscribe() == .served)
        let renewal = rig.store.transaction(token: FakeSubscriptionServer.token, purchased: Self.t0.addingTimeInterval(30 * 86_400),
                                            expires: Self.t0.addingTimeInterval(60 * 86_400), original: 1)
        rig.store.report(renewal)
        await Self.eventually { rig.server.posts.count == 2 }
        #expect(rig.server.posts.last == renewal.signedTransaction)

        // Another product's transactions are not this subscription's. They
        // are handled in turn, so one sent would come before the refund.
        var other = renewal
        other.productID = "com.example.other"
        rig.store.report(other)
        // A refund updates the same transaction with a new signed payload.
        var refund = renewal
        refund.revokedAt = Self.t0.addingTimeInterval(31 * 86_400)
        refund.signedTransaction += "r"
        rig.store.report(refund)
        await Self.eventually { rig.server.posts.count == 3 }
        #expect(rig.server.posts.last == refund.signedTransaction)
        await Self.eventually { await rig.purchases.status.subscription?.active == false }
        await rig.purchases.stop()
    }

    @Test func restoreHandsTheEntitlementOverEvenOneRefusedBefore() async throws {
        let rig = Rig()
        await rig.purchases.refresh()
        rig.store.restore(failing: nil)
        await rig.purchases.restore()
        #expect(await rig.panel()?.lines.last == "No Influx Premium subscription found for this Apple Account.")

        let held = rig.store.transaction(token: FakeSubscriptionServer.token, purchased: Self.t0, expires: Self.t0.addingTimeInterval(86_400))
        rig.store.restore(failing: nil, gives: AppStoreEntitlement(transaction: held, willAutoRenew: true))
        await rig.purchases.restore()
        #expect(rig.server.posts == [held.signedTransaction])
        #expect(await rig.panel()?.actions == [.manage])

        // A restore the reader cancels says nothing.
        rig.store.restore(failing: .cancelled)
        await rig.purchases.restore()
        #expect(await rig.purchases.status.notice == nil)
    }
}
