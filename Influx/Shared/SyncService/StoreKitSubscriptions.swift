import Foundation
import os
import InfluxKit

/// The App Store for Influx Sync's subscription (`AppStoreSubscriptions`),
/// through StoreKit 2 in the embedded InfluxPurchases framework (ADR 0051).
/// The app doesn't link StoreKit: the framework is loaded off the main
/// thread on the first call, which `SyncService` makes only after the first
/// screen and only in a build that names a server and a product.
struct StoreKitSubscriptions: AppStoreSubscriptions {
    func product(id: String) async throws(AppStoreFailure) -> SubscriptionProduct? {
        let response = await PurchasesFramework.call(.init(operation: .product, productID: id))
        try Self.check(response)
        // A product that isn't a subscription is not one Influx can sell.
        guard let product = response.product, let period = product.period.flatMap(Self.period) else { return nil }
        return SubscriptionProduct(id: product.id, displayName: product.displayName, displayPrice: product.displayPrice,
                                   period: period, freeTrial: product.freeTrial.flatMap(Self.period))
    }

    func purchase(id: String, accountToken: UUID) async throws(AppStoreFailure) -> AppStorePurchaseResult {
        let response = await PurchasesFramework.call(.init(operation: .purchase, productID: id, accountToken: accountToken))
        switch response.outcome {
        case .purchased:
            guard let transaction = response.transaction else { throw .failed }
            return .purchased(Self.transaction(transaction))
        case .pending: return .pending
        case .cancelled: return .cancelled
        case .unverified: return .unverified
        default:
            try Self.check(response)
            throw .failed
        }
    }

    func entitlement(id: String) async -> AppStoreEntitlement? {
        let response = await PurchasesFramework.call(.init(operation: .entitlement, productID: id))
        return response.entitlement.map { AppStoreEntitlement(transaction: Self.transaction($0.transaction), willAutoRenew: $0.willAutoRenew) }
    }

    func restore() async throws(AppStoreFailure) {
        try Self.check(await PurchasesFramework.call(.init(operation: .restore, productID: "")))
    }

    func finish(_ transaction: AppStoreTransaction) async {
        _ = await PurchasesFramework.call(.init(operation: .finish, productID: transaction.productID, transactionID: transaction.id))
    }

    func updates(id: String) -> AsyncStream<AppStoreTransaction> {
        let (stream, continuation) = AsyncStream<AppStoreTransaction>.makeStream()
        Task {
            guard let listen = await PurchasesFramework.load()?.listen else {
                continuation.finish()
                return
            }
            listen(id as NSString) { data in
                guard let transaction = PurchaseWire.decode(PurchaseWire.Transaction.self, from: data as Data) else { return }
                continuation.yield(Self.transaction(transaction))
            }
        }
        return stream
    }

    /// Opens the system's sheet for managing subscriptions.
    static func manage(productID: String) async -> Bool {
        await PurchasesFramework.call(.init(operation: .manage, productID: productID)).outcome == .done
    }

    private static func check(_ response: PurchaseWire.Response) throws(AppStoreFailure) {
        switch response.outcome {
        case .done, .purchased, .pending, .unverified: return
        case .cancelled: throw .cancelled
        case .notAllowed: throw .notAllowed
        case .offline: throw .offline
        case .failed: throw .failed
        }
    }

    private static func period(_ wire: PurchaseWire.Period) -> SubscriptionPeriod? {
        SubscriptionPeriod.Unit(rawValue: wire.unit).map { SubscriptionPeriod(wire.count, $0) }
    }

    static func transaction(_ wire: PurchaseWire.Transaction) -> AppStoreTransaction {
        AppStoreTransaction(id: wire.id, originalID: wire.originalID, productID: wire.productID,
                            signedTransaction: wire.signedTransaction, appAccountToken: wire.appAccountToken,
                            purchasedAt: wire.purchasedAt, expiresAt: wire.expiresAt, revokedAt: wire.revokedAt,
                            isFreeTrial: wire.isFreeTrial)
    }
}

/// The InfluxPurchases framework's two entry points, loaded the first time
/// off the main thread: dlopen loads StoreKit with it.
enum PurchasesFramework {
    typealias Reply = @Sendable @convention(block) (NSData) -> Void
    typealias Call = @convention(c) (NSData, @escaping Reply) -> Void
    typealias Listen = @convention(c) (NSString, @escaping Reply) -> Void

    // C function pointers capture nothing.
    struct Symbols: @unchecked Sendable {
        let call: Call
        let listen: Listen
    }

    private static let loaded = OSAllocatedUnfairLock<Symbols?>(initialState: nil)

    static func load() async -> Symbols? {
        if let symbols = loaded.withLock({ $0 }) { return symbols }
        return await Task.detached(priority: .utility) { () -> Symbols? in
            guard let call = EmbeddedFramework.symbol("influx_purchases_call", in: "InfluxPurchases"),
                  let listen = EmbeddedFramework.symbol("influx_purchases_listen", in: "InfluxPurchases") else { return nil }
            let symbols = Symbols(call: unsafeBitCast(call, to: Call.self), listen: unsafeBitCast(listen, to: Listen.self))
            loaded.withLock { $0 = symbols }
            return symbols
        }.value
    }

    static func call(_ request: PurchaseWire.Request) async -> PurchaseWire.Response {
        guard let call = await load()?.call else { return PurchaseWire.Response(.failed) }
        return await withCheckedContinuation { continuation in
            call(PurchaseWire.encode(request) as NSData) { data in
                continuation.resume(returning: PurchaseWire.decode(PurchaseWire.Response.self, from: data as Data) ?? PurchaseWire.Response(.failed))
            }
        }
    }
}
