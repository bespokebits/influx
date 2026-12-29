import Foundation
import Synchronization

// Buying Influx Sync in the app, and handing every purchase to the server
// (ADR 0051, docs/sync-contract.md "The subscription"). The App Store is the
// app's, through StoreKit, behind `AppStoreSubscriptions`; this file holds the
// rules, so they are tested on Linux: when the device asks the server for the
// reader's subscription, what it hands the server and when it tries again,
// and what the Influx Sync section says in each state.

// MARK: - The App Store, as Influx Sync needs it

/// A stretch of time as the App Store counts it: how long a subscription
/// runs before it renews, or how long its free trial lasts.
public struct SubscriptionPeriod: Codable, Sendable, Hashable {
    public enum Unit: String, Codable, Sendable, Hashable {
        case day, week, month, year
    }

    public var count: Int
    public var unit: Unit

    public init(_ count: Int, _ unit: Unit) {
        self.count = count
        self.unit = unit
    }

    /// "a month", "every 3 months": after a price.
    var each: String { count == 1 ? "a \(unit.rawValue)" : "every \(count) \(unit.rawValue)s" }
    /// "First month", "First 2 weeks": before "free".
    var first: String { count == 1 ? "First \(unit.rawValue)" : "First \(count) \(unit.rawValue)s" }
    /// "monthly", or "automatically" when one word doesn't say it.
    var renews: String {
        guard count == 1 else { return "automatically" }
        return switch unit {
        case .day: "daily"
        case .week: "weekly"
        case .month: "monthly"
        case .year: "yearly"
        }
    }
}

/// The subscription product, as the App Store describes it. Nothing here is
/// written into the app: the name, the price, the period and the free trial
/// are StoreKit's.
public struct SubscriptionProduct: Codable, Sendable, Hashable {
    public var id: String
    /// StoreKit's `displayName`.
    public var displayName: String
    /// The price in the reader's storefront's currency, without the
    /// decimals when it is a whole number: "$3", "$2.99".
    public var displayPrice: String
    /// How long each paid period runs.
    public var period: SubscriptionPeriod
    /// The free trial this Apple Account can still start, or nil: the
    /// product has none, or the account has used it.
    public var freeTrial: SubscriptionPeriod?

    public init(id: String, displayName: String, displayPrice: String, period: SubscriptionPeriod, freeTrial: SubscriptionPeriod? = nil) {
        self.id = id
        self.displayName = displayName
        self.displayPrice = displayPrice
        self.period = period
        self.freeTrial = freeTrial
    }
}

/// One verified transaction of the subscription, with the signed form the
/// server checks.
public struct AppStoreTransaction: Codable, Sendable, Hashable {
    public var id: UInt64
    public var originalID: UInt64
    public var productID: String
    /// StoreKit's `jwsRepresentation`, handed to the server as it came.
    public var signedTransaction: String
    /// The token the purchase carried, if any.
    public var appAccountToken: UUID?
    public var purchasedAt: Date
    public var expiresAt: Date?
    /// When the App Store refunded or revoked it.
    public var revokedAt: Date?
    /// Whether this period is the free trial.
    public var isFreeTrial: Bool

    public init(id: UInt64, originalID: UInt64, productID: String, signedTransaction: String, appAccountToken: UUID?,
                purchasedAt: Date, expiresAt: Date?, revokedAt: Date? = nil, isFreeTrial: Bool = false) {
        self.id = id
        self.originalID = originalID
        self.productID = productID
        self.signedTransaction = signedTransaction
        self.appAccountToken = appAccountToken
        self.purchasedAt = purchasedAt
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
        self.isFreeTrial = isFreeTrial
    }

    /// Whether this transaction is newer than `other`: a later purchase (a
    /// renewal), or the same one again with something new (a refund).
    func isNewer(than other: AppStoreTransaction) -> Bool {
        if purchasedAt != other.purchasedAt { return purchasedAt > other.purchasedAt }
        if id != other.id { return id > other.id }
        return revokedAt != nil && other.revokedAt == nil
    }
}

/// What the App Store holds on this device for the subscription: its
/// latest transaction that entitles the Apple Account
/// (`Transaction.currentEntitlements`), and whether it renews.
public struct AppStoreEntitlement: Codable, Sendable, Hashable {
    public var transaction: AppStoreTransaction
    /// The renewal information's `willAutoRenew`; nil when StoreKit gave
    /// none.
    public var willAutoRenew: Bool?

    public init(transaction: AppStoreTransaction, willAutoRenew: Bool?) {
        self.transaction = transaction
        self.willAutoRenew = willAutoRenew
    }
}

/// How a purchase ended.
public enum AppStorePurchaseResult: Codable, Sendable, Hashable {
    /// Bought, and StoreKit verified the transaction.
    case purchased(AppStoreTransaction)
    /// It waits for someone's approval (Ask to Buy) or an action of the
    /// buyer; the transaction comes later through `updates`.
    case pending
    /// The reader closed the App Store's sheet.
    case cancelled
    /// Bought, but StoreKit couldn't verify the transaction.
    case unverified
}

/// Why the App Store didn't do what was asked.
public enum AppStoreFailure: Error, Codable, Sendable, Hashable {
    /// The reader closed the App Store's prompt.
    case cancelled
    /// This device doesn't allow purchases (Screen Time, a managed device).
    case notAllowed
    /// The App Store wasn't reached.
    case offline
    /// Anything else.
    case failed
}

/// The App Store's subscription calls, as Influx Sync uses them: the app
/// implements this with StoreKit 2 (in the embedded InfluxPurchases
/// framework), the tests with a fake.
public protocol AppStoreSubscriptions: Sendable {
    /// The product with this ID, or nil when the App Store has none.
    func product(id: String) async throws(AppStoreFailure) -> SubscriptionProduct?
    /// Buys the product, with `accountToken` as the purchase's
    /// `appAccountToken`.
    func purchase(id: String, accountToken: UUID) async throws(AppStoreFailure) -> AppStorePurchaseResult
    /// The latest verified transaction of the product that entitles this
    /// Apple Account now, or nil.
    func entitlement(id: String) async -> AppStoreEntitlement?
    /// `AppStore.sync()`: asks the App Store for this Apple Account's
    /// transactions again. It may ask the reader to sign in.
    func restore() async throws(AppStoreFailure)
    /// Marks a transaction as delivered (`Transaction.finish()`). Until then
    /// StoreKit hands it to `updates` again at each launch.
    func finish(_ transaction: AppStoreTransaction) async
    /// Every verified transaction of the product that StoreKit reports
    /// (`Transaction.updates`): renewals, refunds, Ask to Buy approvals,
    /// purchases on other devices, and at launch the ones not finished.
    func updates(id: String) -> AsyncStream<AppStoreTransaction>
}

// MARK: - The state

/// What the device knows of the reader's subscription, for the section.
public struct SyncSubscriptionStatus: Sendable, Hashable {
    /// The server's answer.
    public enum Server: Sendable, Hashable {
        /// Not asked yet, or this device isn't signed in.
        case unknown
        /// The last request didn't reach the server, or it failed.
        case unreachable
        case answered(SyncSubscription)
    }

    public enum Product: Sendable, Hashable {
        case unknown
        case loaded(SubscriptionProduct)
        /// The App Store has no product by this ID, or couldn't be asked.
        case unavailable
    }

    /// What the last thing the reader did has to say, until the next.
    public enum Notice: Sendable, Hashable {
        /// Restore found no subscription on this Apple Account.
        case nothingToRestore
        /// StoreKit couldn't verify the purchase.
        case unverified
        case notAllowed
        case appStoreOffline
        case appStoreFailed
    }

    public var server: Server = .unknown
    public var product: Product = .unknown
    /// What the App Store holds on this device, when it was read.
    public var entitlement: AppStoreEntitlement?
    /// A purchase waits for approval (Ask to Buy).
    public var waitingForApproval = false
    /// The server refused the last purchase this device handed it
    /// (`purchase_refused`): it belongs to another reader, or isn't one
    /// the server takes.
    public var refused = false
    /// A purchase the server hasn't taken yet: it is handed over again
    /// until it is.
    public var handOverWaiting = false
    /// How many times a purchase that waited for approval on this device
    /// was approved and the server then served the reader. The app turns
    /// reading feeds through Influx Sync on each time, as Subscribe does:
    /// the reader asked for it before the approval came.
    public var approvedAndServed = 0
    public var notice: Notice?

    public init() {}

    /// The server's answer, if it gave one.
    public var subscription: SyncSubscription? {
        if case .answered(let subscription) = server { subscription } else { nil }
    }
}

/// How the reader's Subscribe ended, for the app.
public enum SyncSubscribeOutcome: Sendable, Hashable {
    /// The server took the purchase and serves the reader's feeds now.
    case served
    /// Bought; the server hasn't taken it yet, or doesn't serve yet. The
    /// section says why.
    case bought
    /// Nothing was bought.
    case notBought
}

/// Where the device keeps when a purchase made here was sent for approval
/// (Ask to Buy), or nil. The approval can come after the app quit, so the
/// app keeps it on disk; tests keep it in memory.
public struct PendingApproval: Sendable {
    public let read: @Sendable () -> Date?
    public let write: @Sendable (Date?) -> Void

    public init(read: @escaping @Sendable () -> Date?, write: @escaping @Sendable (Date?) -> Void) {
        self.read = read
        self.write = write
    }

    /// Kept in memory only: forgotten when the process ends.
    public static func inMemory() -> PendingApproval {
        let stored = Box()
        return PendingApproval(read: { stored.value.withLock { $0 } }, write: { value in stored.value.withLock { $0 = value } })
    }

    private final class Box: Sendable {
        let value = Mutex<Date?>(nil)
    }
}

// MARK: - The rules

/// Influx Sync's subscription on this device: reading it from the server,
/// buying it, restoring it, and handing every purchase StoreKit reports to
/// the server, so a reader who paid is always served.
///
/// - The device asks the server (`GET /v1/subscription`) when it starts
///   after the first screen, when the section opens, and after a sign-in,
///   and then the App Store for the product and what it holds. A server
///   that doesn't require a subscription yet still takes one, so a build
///   that names the product sells it before the server requires it.
/// - Every transaction of the product goes to the server
///   (`POST /v1/subscription`): a purchase made here, a restored one, the
///   entitlement found at start or when the section opens while the server
///   doesn't serve or knows an older period, and each one from
///   `Transaction.updates`.
/// - A transaction is finished only once the server has answered for it,
///   taken or refused, so StoreKit hands an unfinished one over again at
///   the next launch. When the server isn't reached, the newest one waits
///   here and is tried again after a delay that doubles from 30 seconds to
///   an hour, when the app comes on screen, and after a sign-in.
/// - A refused purchase isn't tried again: the server would refuse it
///   again. The section says so; Restore asks again.
public actor SyncServicePurchases {
    public nonisolated let productID: String
    public nonisolated let subscription: SyncServiceSubscription
    private let store: any AppStoreSubscriptions
    private let sleep: @Sendable (Duration) async throws -> Void

    public private(set) var status = SyncSubscriptionStatus()
    /// The newest transaction the server hasn't answered for.
    private var waiting: AppStoreTransaction?
    /// A refusal is specific to a reader. A refund can change the signed
    /// payload without changing the transaction ID.
    private struct Submission: Hashable {
        let readerID: String
        let signed: String
    }
    private enum Outcome { case accepted, refused }
    private var completed: [Submission: Outcome] = [:]
    /// A new sign-in must not wait on a request whose answer belongs
    /// to a session that has ended, even for the same reader.
    private struct InFlight: Hashable {
        let session: SyncServiceSession
        let signed: String
    }
    private var submissions: [InFlight: Task<Void, Never>] = [:]
    /// Keeps when a purchase made here was sent for approval (Ask to Buy).
    private let pendingApproval: PendingApproval
    private let now: @Sendable () -> Date
    private var retries = 0
    private var retrying: Task<Void, Never>?
    private var listening: Task<Void, Never>?
    private var watchers: [UUID: AsyncStream<SyncSubscriptionStatus>.Continuation] = [:]

    /// The first wait before a purchase is handed over again, and the
    /// longest.
    public static let firstRetry: Duration = .seconds(30)
    public static let longestRetry: Duration = .seconds(60 * 60)
    /// How long an Ask to Buy request waits for the organizer: Apple's
    /// "Approve what kids buy and download with Ask to Buy" says a request
    /// not approved within 24 hours must be made again. StoreKit never
    /// reports a declined request, so the section stops saying it waits
    /// after this.
    public static let approvalWindow: TimeInterval = 24 * 60 * 60

    /// `now` and `sleep` are for tests.
    public init(productID: String, subscription: SyncServiceSubscription, store: any AppStoreSubscriptions,
                pendingApproval: PendingApproval = .inMemory(),
                now: @escaping @Sendable () -> Date = Date.init,
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.productID = productID
        self.subscription = subscription
        self.store = store
        self.pendingApproval = pendingApproval
        self.now = now
        self.sleep = sleep
    }

    /// The wait before the `attempt`th try again (from 1).
    public static func retryDelay(attempt: Int) -> Duration {
        let doublings = min(max(attempt - 1, 0), 10)
        let seconds = 30 * (1 << doublings)
        return min(.seconds(seconds), longestRetry)
    }

    /// The status now and after each change.
    public func changes() -> AsyncStream<SyncSubscriptionStatus> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<SyncSubscriptionStatus>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.yield(status)
        watchers[id] = continuation
        continuation.onTermination = { _ in Task { await self.stopWatching(id) } }
        return stream
    }

    private func stopWatching(_ id: UUID) {
        watchers[id] = nil
    }

    private func publish() {
        // A purchase handover and an unanswered subscription check share
        // the retry timer. Keep it only while one of them still needs it.
        if waiting == nil, status.server != .unreachable {
            resetRetry()
        }
        for watcher in watchers.values { watcher.yield(status) }
    }

    private var sessions: any SyncServiceSessionProvider { subscription.client.sessions }

    // MARK: Starting

    /// Starts listening to StoreKit's transactions and reads the
    /// subscription once. The app calls it after the first screen, never
    /// before. Calling it again does nothing.
    public func start() async {
        guard listening == nil else { return }
        let updates = store.updates(id: productID)
        listening = Task { [weak self] in
            for await transaction in updates {
                guard let self else { return }
                await self.received(transaction)
            }
        }
        if subscription.requiresPurchase { await subscription.recheckThrough(self) }
        await refresh()
    }

    /// Stops listening and trying again, for tests and a build that drops
    /// Influx Sync.
    public func stop() {
        listening?.cancel()
        listening = nil
        resetRetry()
    }

    // MARK: Reading

    /// Reads the subscription from the server, then the product and what
    /// the App Store holds, and hands the entitlement over when the server
    /// doesn't know it. A purchase waiting
    /// to be handed over goes first. With no session it forgets everything.
    public func refresh() async {
        guard let session = await sessions.session() else {
            let waitingNow = status.handOverWaiting, product = status.product
            status = SyncSubscriptionStatus()
            status.handOverWaiting = waitingNow
            status.product = product
            publish()
            return
        }
        if waiting != nil { await handOverWaiting() }
        let answer: SyncSubscription
        do throws(SyncServiceError) {
            answer = try await subscription.refresh()
        } catch .signedOut {
            status = SyncSubscriptionStatus()
            status.handOverWaiting = waiting != nil
            publish()
            return
        } catch {
            status.server = .unreachable
            publish()
            // A store build cannot use a served route to discover that
            // access has returned. Retry verification even without a
            // pending transaction, including while the app stays open.
            if subscription.requiresPurchase, listening != nil {
                switch error {
                case .offline, .serverError, .badResponse: scheduleRetry(after: nil)
                case .retryLater(let date): scheduleRetry(after: date)
                default: break
                }
            }
            return
        }
        status.server = .answered(answer)
        noteApproval(answer)
        publish()
        // Read again each time: the account's right to the free trial ends
        // once it is used, here or on another device, and a price can change.
        await loadProduct()
        let entitlement = await store.entitlement(id: productID)
        status.entitlement = entitlement
        // A request sent for approval, here or before the app last quit,
        // waits until StoreKit holds the subscription, for as long as
        // Apple keeps the request.
        let asked = pendingApproval.read()
        status.waitingForApproval = entitlement == nil && !answer.active
            && asked.map { now().timeIntervalSince($0) < Self.approvalWindow } == true
        publish()
        if let entitlement, shouldHandOver(entitlement.transaction, given: answer) {
            await handOver(entitlement.transaction, as: session)
        }
    }

    /// Reads the product for someone who isn't signed in, so Settings can
    /// name the price before they are. Asked only when that is on screen.
    public func readOffer() async {
        guard await sessions.session() == nil else { return }
        await loadProduct()
    }

    private func loadProduct() async {
        do throws(AppStoreFailure) {
            status.product = try await store.product(id: productID).map { .loaded($0) } ?? .unavailable
        } catch {
            status.product = .unavailable
        }
        publish()
    }

    /// Whether the entitlement StoreKit holds tells the server something:
    /// it doesn't serve the reader, or knows an earlier end.
    private func shouldHandOver(_ transaction: AppStoreTransaction, given answer: SyncSubscription) -> Bool {
        if !answer.active { return true }
        guard let ends = transaction.expiresAt else { return false }
        return answer.expiresAt.map { $0 < ends } ?? true
    }

    // MARK: What the reader does

    /// Buys the subscription with the reader's account token and hands the
    /// purchase to the server.
    public func subscribe() async -> SyncSubscribeOutcome {
        status.notice = nil
        if status.subscription?.accountTokenUUID == nil { await refresh() }
        guard let answer = status.subscription, let token = answer.accountTokenUUID else {
            publish()
            return .notBought
        }
        let result: AppStorePurchaseResult
        do throws(AppStoreFailure) {
            result = try await store.purchase(id: productID, accountToken: token)
        } catch {
            status.notice = Self.notice(for: error)
            publish()
            return .notBought
        }
        switch result {
        case .purchased(let transaction):
            status.waitingForApproval = false
            status.refused = false
            // A subscription just bought renews until the reader cancels
            // it, and StoreKit's current entitlements can lag behind the
            // purchase: the section says so from this transaction.
            status.entitlement = AppStoreEntitlement(transaction: transaction, willAutoRenew: true)
            publish()
            await handOver(transaction, as: sessions.session())
            return status.subscription?.active == true ? .served : .bought
        case .pending:
            status.waitingForApproval = true
            pendingApproval.write(now())
            publish()
            return .notBought
        case .cancelled:
            publish()
            return .notBought
        case .unverified:
            status.notice = .unverified
            publish()
            return .notBought
        }
    }

    /// Restore Purchases: asks the App Store for this Apple Account's
    /// transactions again (`AppStore.sync()`), then hands the subscription's
    /// entitlement to the server, even one it refused before.
    public func restore() async {
        status.notice = nil
        publish()
        do throws(AppStoreFailure) {
            try await store.restore()
        } catch .cancelled {
            return
        } catch {
            status.notice = Self.notice(for: error)
            publish()
            return
        }
        guard let entitlement = await store.entitlement(id: productID) else {
            status.entitlement = nil
            status.notice = .nothingToRestore
            publish()
            return
        }
        status.entitlement = entitlement
        status.refused = false
        publish()
        await handOver(entitlement.transaction, as: sessions.session(), restoring: true)
    }

    private static func notice(for failure: AppStoreFailure) -> SyncSubscriptionStatus.Notice? {
        switch failure {
        case .cancelled: nil
        case .notAllowed: .notAllowed
        case .offline: .appStoreOffline
        case .failed: .appStoreFailed
        }
    }

    // MARK: Handing purchases over

    /// A transaction StoreKit reported (`Transaction.updates`).
    func received(_ transaction: AppStoreTransaction) async {
        guard transaction.productID == productID else { return }
        let session = await sessions.session()
        if let session, completed[Submission(readerID: session.readerID, signed: transaction.signedTransaction)] != nil {
            return
        }
        status.waitingForApproval = false
        if transaction.revokedAt == nil { status.refused = false }
        publish()
        await handOver(transaction, as: session)
    }

    /// The app came on screen. Give a waiting purchase priority over
    /// retrying an unanswered subscription check.
    public func cameOnScreen() async {
        if waiting != nil {
            await handOverWaiting()
        } else if subscription.requiresPurchase, status.server == .unreachable {
            await refresh()
        }
    }

    private func hold(_ transaction: AppStoreTransaction) {
        if let waiting, !transaction.isNewer(than: waiting) { return }
        if waiting == nil { resetRetry() }
        waiting = transaction
        status.handOverWaiting = true
        publish()
    }

    private func handOverWaiting() async {
        guard let waiting else { return }
        await handOver(waiting, as: sessions.session())
    }

    /// Both the entitlement read and the update can report an approval.
    /// Share the entire handover, including finish, until the server has
    /// answered. An explicit Restore can resend a completed transaction.
    private func handOver(_ transaction: AppStoreTransaction, as session: SyncServiceSession?, restoring: Bool = false) async {
        guard transaction.productID == productID else { return }
        guard let session else {
            if !completed.keys.contains(where: { $0.signed == transaction.signedTransaction }) { hold(transaction) }
            return
        }
        let key = Submission(readerID: session.readerID, signed: transaction.signedTransaction)
        let request = InFlight(session: session, signed: key.signed)
        if let submission = submissions[request] {
            await submission.value
            return
        }
        if restoring { completed[key] = nil }
        if let outcome = completed[key] {
            status.refused = outcome == .refused
            if waiting?.signedTransaction == key.signed { answered(for: transaction) }
            publish()
            return
        }
        let submission = Task {
            defer { submissions[request] = nil }
            await submit(transaction, as: session, key: key)
        }
        submissions[request] = submission
        await submission.value
    }

    private func submit(_ transaction: AppStoreTransaction, as session: SyncServiceSession, key: Submission) async {
        do throws(SyncServiceError) {
            let answer = try await subscription.submitPurchase(signedTransaction: key.signed, as: session)
            status.server = .answered(answer)
            status.refused = false
            completed[key] = .accepted
            noteApproval(answer)
            answered(for: transaction)
            await store.finish(transaction)
        } catch let error where error.isPurchaseRefused {
            completed[key] = .refused
            status.refused = true
            answered(for: transaction)
            await store.finish(transaction)
        } catch .signedOut {
            // The next reader may already have received an answer while
            // the previous session's request was outstanding.
            if let current = await sessions.session(),
               completed[Submission(readerID: current.readerID, signed: key.signed)] != nil { return }
            hold(transaction)
        } catch .offline, .serverError, .badResponse {
            hold(transaction)
            scheduleRetry(after: nil)
        } catch .retryLater(let date) {
            hold(transaction)
            scheduleRetry(after: date)
        } catch {
            // Any other refusal won't change by trying again; StoreKit
            // hands an unfinished transaction over at the next launch.
            answered(for: transaction)
            if status.server == .unknown { status.server = .unreachable }
        }
        publish()
    }

    /// A purchase made here waited for approval and the server now knows
    /// it, whichever way it heard: counted once, for the app. A server that
    /// serves every reader served this one before, so that says nothing.
    private func noteApproval(_ answer: SyncSubscription) {
        guard pendingApproval.read() != nil, answer.active else { return }
        pendingApproval.write(nil)
        status.approvedAndServed += 1
    }

    /// The server answered for `transaction`: it no longer waits, and
    /// neither does an older one.
    private func answered(for transaction: AppStoreTransaction) {
        if let waiting, !waiting.isNewer(than: transaction) {
            self.waiting = nil
            resetRetry()
        }
        status.handOverWaiting = waiting != nil
    }

    private func resetRetry() {
        retries = 0
        retrying?.cancel()
        retrying = nil
    }

    private func scheduleRetry(after date: Date?) {
        guard retrying == nil else { return }
        retries += 1
        var delay = Self.retryDelay(attempt: retries)
        if let date {
            let seconds = min(max(date.timeIntervalSinceNow, 0), 60 * 60)
            delay = max(delay, .seconds(seconds))
        }
        let sleep = sleep
        retrying = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            await self?.retry()
        }
    }

    private func retry() async {
        guard !Task.isCancelled else { return }
        retrying = nil
        await cameOnScreen()
    }
}

// MARK: - What the section says

/// The subscription's part of the Influx Sync section: what it says, the
/// offer when there is one, and the buttons. Made from the status alone,
/// so every state's words are tested on Linux.
public struct SubscriptionPanel: Sendable, Hashable {
    public enum Action: String, Sendable, Hashable, CaseIterable {
        case startTrial, subscribe, subscribeAgain, restore, manage, tryAgain
    }

    /// What a subscription costs, shown before Subscribe. What it buys is
    /// said above it, at the top of the section.
    public struct Offer: Sendable, Hashable {
        /// The product's name, as the App Store gives it.
        public var title: String
        /// The free trial, the price and how often it renews.
        public var terms: String
    }

    public var lines: [String]
    public var offer: Offer?
    public var actions: [Action]

    public init(lines: [String], offer: Offer? = nil, actions: [Action] = []) {
        self.lines = lines
        self.offer = offer
        self.actions = actions
    }

    /// The panel for `status`, or nil when there is nothing to show: this
    /// device isn't signed in or hasn't heard yet. `links` is whether the build names both the terms of
    /// use and the privacy policy: without them there is no Subscribe.
    /// `device` is "iPhone" or "Mac"; `date` writes a date.
    public static func make(_ status: SyncSubscriptionStatus, links: Bool, device: String,
                            date: (Date) -> String) -> SubscriptionPanel? {
        var panel: SubscriptionPanel
        switch status.server {
        case .unknown:
            guard status.handOverWaiting else { return nil }
            panel = SubscriptionPanel(lines: [paidWaiting])
        case .unreachable:
            panel = SubscriptionPanel(lines: [unreachable] + (status.handOverWaiting ? [paidWaiting] : []), actions: [.tryAgain])
        case .answered(let answer):
            if answer.active {
                panel = SubscriptionPanel(lines: [active(answer, status, date: date)], actions: [.manage])
            } else {
                panel = inactive(answer, status, links: links, device: device, date: date)
            }
        }
        if let notice = status.notice { panel.lines.append(text(for: notice, device: device)) }
        return panel
    }

    /// What an active reader reads: until when, what comes after, and the
    /// price when the App Store gave it.
    private static func active(_ answer: SyncSubscription, _ status: SyncSubscriptionStatus, date: (Date) -> String) -> String {
        let price = if case .loaded(let product) = status.product { Self.price(product) } else { String?.none }
        let renews = status.entitlement?.willAutoRenew
        if let transaction = status.entitlement?.transaction, transaction.isFreeTrial, let ends = transaction.expiresAt,
           // Once the server knows a later end, the trial has turned into a
           // paid period this device hasn't seen yet. A minute allows for
           // the two clocks' rounding.
           answer.expiresAt.map({ $0 <= ends.addingTimeInterval(60) }) ?? true {
            return trial(until: date(ends), renews: renews, price: price)
        }
        return paid(until: answer.expiresAt.map(date), renews: renews, price: price)
    }

    private static func inactive(_ answer: SyncSubscription, _ status: SyncSubscriptionStatus, links: Bool,
                                 device: String, date: (Date) -> String) -> SubscriptionPanel {
        let ended = answer.expiresAt.map { ended(on: date($0)) } ?? required
        if status.refused {
            return SubscriptionPanel(lines: [ended, refused], actions: [.restore, .manage])
        }
        if status.handOverWaiting {
            return SubscriptionPanel(lines: [paidWaiting], actions: [.tryAgain])
        }
        if status.waitingForApproval {
            return SubscriptionPanel(lines: [ended, waitingForApproval], actions: [.restore])
        }
        if status.entitlement != nil {
            // The App Store holds a subscription the server doesn't serve
            // yet: buying again would only return the same one.
            return SubscriptionPanel(lines: [ended, checking], actions: [.restore, .manage])
        }
        guard answer.accountTokenUUID != nil else {
            return SubscriptionPanel(lines: [ended, noToken], actions: [.tryAgain])
        }
        switch status.product {
        case .unknown:
            return SubscriptionPanel(lines: [ended], actions: [.restore])
        case .unavailable:
            return SubscriptionPanel(lines: [ended, unavailable], actions: [.restore])
        case .loaded(let product):
            let subscribe: Action = answer.expiresAt == nil ? .subscribe : .subscribeAgain
            let buy: [Action] = links ? [product.freeTrial == nil ? subscribe : .startTrial] : []
            // Someone who never subscribed reads the offer alone.
            return SubscriptionPanel(lines: answer.expiresAt == nil ? [] : [ended],
                                     offer: Offer(title: product.displayName, terms: terms(product)), actions: buy + [.restore])
        }
    }

    // MARK: The words

    /// "$3 a month"
    static func price(_ product: SubscriptionProduct) -> String { "\(product.displayPrice) \(product.period.each)" }
    /// "First month free, then $3 a month"
    static func cost(_ product: SubscriptionProduct) -> String {
        product.freeTrial.map { "\($0.first) free, then \(price(product))" } ?? price(product)
    }
    /// The same for what the App Store last answered, or nil without a product.
    public static func cost(_ status: SyncSubscriptionStatus) -> String? {
        if case .loaded(let product) = status.product { cost(product) } else { nil }
    }
    /// "First month free, then $3 a month. Renews monthly until you cancel."
    static func terms(_ product: SubscriptionProduct) -> String {
        "\(cost(product)). Renews \(product.period.renews) until you cancel."
    }
    public static let required = "Influx Premium is a subscription. Influx syncs through iCloud without it."
    public static func ended(on date: String) -> String {
        "Your subscription ended \(date). Influx still syncs through iCloud."
    }
    static func trial(until date: String, renews: Bool?, price: String?) -> String {
        switch renews {
        case true?: price.map { "Free until \(date). Then \($0)." } ?? "Free until \(date). Then it renews."
        case false?: "Free until \(date). It won’t renew."
        case nil: "Free until \(date)."
        }
    }
    static func paid(until date: String?, renews: Bool?, price: String?) -> String {
        guard let date else { return "You’re subscribed to Influx Premium." }
        return switch renews {
        case true?: (price.map { "\($0). " } ?? "") + "Renews \(date)."
        case false?: "Your subscription ends \(date). It won’t renew."
        case nil: "You’re subscribed until \(date)."
        }
    }
    public static let refused = "Influx Premium didn’t accept this purchase. Sign in with the Apple Account you subscribed with."
    public static let paidWaiting = "You’re subscribed. Influx Premium will start as soon as it can be reached."
    public static let waitingForApproval = "The purchase is waiting for approval. Influx Premium starts once it is approved."
    public static let checking = "The App Store has a subscription for this Apple Account. Influx is telling Influx Premium."
    public static let unreachable = "Couldn’t reach Influx Premium to check your subscription."
    public static let unavailable = "The App Store doesn’t offer Influx Premium right now."
    public static let noToken = "Influx Premium didn’t give an account Influx can buy for. Try again later."

    public static func text(for notice: SyncSubscriptionStatus.Notice, device: String) -> String {
        switch notice {
        case .nothingToRestore: "No Influx Premium subscription found for this Apple Account."
        case .unverified: "The App Store couldn’t confirm the purchase. Use Restore Purchases to try again."
        case .notAllowed: "This \(device) doesn’t allow purchases. Check Screen Time in Settings."
        case .appStoreOffline: "Couldn’t reach the App Store. Check your connection and try again."
        case .appStoreFailed: "The App Store couldn’t finish. Try again."
        }
    }

    public static func title(_ action: Action) -> String {
        switch action {
        case .startTrial: "Start Free Trial"
        case .subscribe: "Subscribe"
        case .subscribeAgain: "Subscribe Again"
        case .restore: "Restore Purchases"
        case .manage: "Manage Subscription"
        case .tryAgain: "Try Again"
        }
    }
}
