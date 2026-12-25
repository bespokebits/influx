// Influx Sync's subscription through the real StoreKit calls (ADR 0051), in
// StoreKit's local test environment: a configuration file in this test
// bundle (StoreKit/InfluxSyncTest.storekit) with a made-up product, driven by
// SKTestSession. Each call goes through the app's `StoreKitSubscriptions`
// and the embedded InfluxPurchases framework, as in the app.
//
// The test environment signs transactions with a local certificate, not the
// App Store's, and marks them `Xcode`: a real server refuses them. So these
// tests check what the device sends, not what a server makes of it.
//
// On iOS, run these with InfluxStoreKitSetup-iOS before them, as the scheme
// does. Alone on a new or erased simulator, a purchase waits for a sign-in
// and times out (StoreKitSetupTests.swift).
import Foundation
import StoreKitTest
import Testing
import InfluxKit
@testable import Influx

private final class BundleToken {}

/// What `updates` delivered, oldest first.
private final class Delivered: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [AppStoreTransaction] = []
    var all: [AppStoreTransaction] { lock.withLock { _all } }
    func add(_ transaction: AppStoreTransaction) { lock.withLock { _all.append(transaction) } }
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct StoreKitSubscriptionsTests {
    static let productID = "com.example.influx.sync.monthly"

    static func session() throws -> SKTestSession {
        let url = try #require(Bundle(for: BundleToken.self).url(forResource: "InfluxSyncTest", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
        return session
    }

    /// Says which step a test is on, in the test log, for a step that hangs.
    static func step(_ name: String) {
        FileHandle.standardError.write(Data("INFLUX-STEP \(name)\n".utf8))
    }

    /// Polls `condition` until it holds, for at most `seconds`.
    static func eventually(_ seconds: Int = 15, _ condition: () async -> Bool) async -> Bool {
        for _ in 0..<(seconds * 20) {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    /// The claims of a signed transaction, without checking its signature.
    static func claims(_ signed: String) -> [String: Any]? {
        let parts = signed.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var text = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        guard let data = Data(base64Encoded: text) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    @Test func theProductComesFromTheAppStoreNotTheApp() async throws {
        let session = try Self.session()
        let store = StoreKitSubscriptions()
        let product = try #require(try await store.product(id: Self.productID))
        #expect(product.displayName == "Influx Premium Test")
        // A whole price is written without its decimals.
        #expect(product.displayPrice == "$3")
        #expect(product.period == SubscriptionPeriod(1, .month))
        #expect(product.freeTrial == SubscriptionPeriod(1, .month))
        #expect(try await store.product(id: "com.example.none") == nil)
        _ = session
    }

    @Test func aPurchaseCarriesTheTokenThenRenewsAndIsRefunded() async throws {
        let session = try Self.session()
        let store = StoreKitSubscriptions()
        let delivered = Delivered()
        let updates = store.updates(id: Self.productID)
        // Never awaited: StoreKit's sequence doesn't end when cancelled.
        let listening = Task.detached { for await transaction in updates { delivered.add(transaction) } }
        defer { listening.cancel() }

        let token = UUID()
        Self.step("purchase")
        guard case .purchased(let bought) = try await store.purchase(id: Self.productID, accountToken: token) else {
            Issue.record("not purchased")
            return
        }
        #expect(bought.appAccountToken == token)
        #expect(bought.expiresAt != nil && bought.revokedAt == nil)
        // The first month is the free trial, and the account has had it.
        #expect(bought.isFreeTrial)
        #expect(await Self.eventually { (try? await store.product(id: Self.productID)).map { $0.freeTrial == nil } == true })
        let claims = try #require(Self.claims(bought.signedTransaction))
        #expect((claims["appAccountToken"] as? String)?.lowercased() == token.uuidString.lowercased())
        #expect(claims["productId"] as? String == Self.productID)

        Self.step("entitlement")
        // The Mac's test environment can take a moment to list it.
        #expect(await Self.eventually { await store.entitlement(id: Self.productID)?.transaction.id == bought.id })
        #expect(await store.entitlement(id: Self.productID)?.willAutoRenew == true)
        Self.step("finish")
        await store.finish(bought)
        _ = session
        #if os(iOS)
        // The Mac's test environment, in a hosted unit test, doesn't hand
        // SKTestSession's renewals and refunds to `Transaction.updates`
        // (tried 2026-12-06, Xcode 27.2): the iPhone scheme covers them.
        Self.step("renew")

        // A renewal arrives through updates.
        try session.forceRenewalOfSubscription(productIdentifier: Self.productID)
        #expect(await Self.eventually { delivered.all.contains { $0.originalID == bought.originalID && $0.id != bought.id } })
        let renewal = try #require(delivered.all.last { $0.id != bought.id })
        #expect(renewal.appAccountToken == token)
        #expect(!renewal.isFreeTrial)
        #expect(await Self.eventually { await store.entitlement(id: Self.productID)?.transaction.id == renewal.id })

        // A refund too, and then nothing entitles the account.
        Self.step("refund")
        try session.refundTransaction(identifier: UInt(renewal.id))
        #expect(await Self.eventually { delivered.all.contains { $0.id == renewal.id && $0.revokedAt != nil } })
        #expect(await Self.eventually { await store.entitlement(id: Self.productID) == nil })
        #endif
    }

    @Test func aLapsedSubscriptionEntitlesNothingAndRestoreAsksTheAppStore() async throws {
        let session = try Self.session()
        let store = StoreKitSubscriptions()
        Self.step("purchase")
        guard case .purchased = try await store.purchase(id: Self.productID, accountToken: UUID()) else {
            Issue.record("not purchased")
            return
        }
        #expect(await Self.eventually { await store.entitlement(id: Self.productID) != nil })
        #if os(iOS)
        // As for renewals: the Mac's test environment doesn't apply this.
        try session.disableAutoRenewForTransaction(identifier: UInt(try #require(session.allTransactions().last).identifier))
        #expect(await Self.eventually { await store.entitlement(id: Self.productID)?.willAutoRenew == false })
        #endif

        Self.step("expire")
        try session.expireSubscription(productIdentifier: Self.productID)
        #expect(await Self.eventually { await store.entitlement(id: Self.productID) == nil })

        Self.step("restore")
        try await store.restore()
    }

    @Test func aPurchaseWaitingForApprovalSaysPending() async throws {
        let session = try Self.session()
        session.askToBuyEnabled = true
        defer { session.askToBuyEnabled = false }
        let store = StoreKitSubscriptions()
        #expect(try await store.purchase(id: Self.productID, accountToken: UUID()) == .pending)
    }

    /// The whole path: the reader's token from the server goes into the
    /// purchase, and the signed transaction goes to the server.
    @MainActor
    @Test func subscribeHandsTheSignedPurchaseToTheServer() async throws {
        let session = try Self.session()
        let server = StubSyncServer(subscription: .required)
        let selling = SyncService.Selling(productID: Self.productID, store: StoreKitSubscriptions(),
                                          terms: URL(string: "https://example.com/terms"), privacy: URL(string: "https://example.com/privacy"),
                                          manage: { _ in })
        let service = SyncService(server: SyncServiceStub.server, store: try InfluxStore.inMemory(), credentials: InMemoryCredentialStore(),
                                  placeKeys: SyncServiceStub.placeKeys(), http: server, apple: StubAppleSignIn(), transport: nil, selling: selling)
        service.start()
        try await SyncServiceTests.eventually { service.isSignedIn == false }
        await service.signIn()
        try await SyncServiceTests.eventually { service.isSignedIn == true }
        await service.readSubscription()
        try await SyncServiceTests.eventually { service.subscriptionPanel?.actions.contains(.startTrial) == true }
        await service.subscribe()
        let signed = try #require(server.purchases.last)
        let claims = try #require(Self.claims(signed))
        #expect((claims["appAccountToken"] as? String)?.lowercased() == SyncServiceStub.accountToken.uuidString.lowercased())
        #expect(claims["environment"] as? String == "Xcode")
        // The stand-in takes only its own signed form; refused, it says so.
        try await SyncServiceTests.eventually { service.subscription.refused }
        _ = session
    }
}
