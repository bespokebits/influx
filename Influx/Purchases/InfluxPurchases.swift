// Influx Sync's subscription through StoreKit 2 (ADR 0051), in a framework of
// its own: the app embeds it without linking it and loads it after the first
// screen, only in a build that names a server and a product, so StoreKit
// stays out of launch (as InfluxMetrics keeps it out for field reports). The
// app calls `influx_purchases_call` and `influx_purchases_listen` through
// dlsym, with the JSON of PurchaseWire.swift.
//
// This file only talks to StoreKit. What to hand the server and when, and
// what the section says, are InfluxKit's (`SyncServicePurchases`).
import Foundation
import os
import StoreKit
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Hands the app a JSON reply.
public typealias Reply = @Sendable @convention(block) (NSData) -> Void

private let log = Logger(subsystem: "dev.bespokebits.influx", category: "Purchases")

/// Runs one request (`PurchaseWire.Request`) and replies once with a
/// `PurchaseWire.Response`. Returns at once.
@_cdecl("influx_purchases_call")
public func influx_purchases_call(_ request: NSData, _ reply: @escaping Reply) {
    let data = request as Data
    Task {
        let response: PurchaseWire.Response
        if let request = PurchaseWire.decode(PurchaseWire.Request.self, from: data) {
            response = await handle(request)
        } else {
            response = PurchaseWire.Response(.failed)
        }
        reply(PurchaseWire.encode(response) as NSData)
    }
}

/// Listens to `Transaction.updates` for one product and hands the app each
/// verified transaction (`PurchaseWire.Transaction`) as it comes. The first
/// call starts it; later calls change where transactions go.
@_cdecl("influx_purchases_listen")
public func influx_purchases_listen(_ productID: NSString, _ deliver: @escaping Reply) {
    let id = productID as String
    let starts = listener.withLock { state in
        state.deliver = deliver
        defer { state.started = true }
        return !state.started
    }
    guard starts else { return }
    Task.detached(priority: .utility) {
        for await result in Transaction.updates {
            guard case .verified(let transaction) = result else {
                log.notice("an unverified transaction from updates, not handed on")
                continue
            }
            guard transaction.productID == id else { continue }
            held.withLock { $0[transaction.id] = transaction }
            let wire = PurchaseWire.Transaction(transaction, signed: result.jwsRepresentation)
            listener.withLock { $0.deliver }?(PurchaseWire.encode(wire) as NSData)
        }
    }
}

private struct ListenerState: Sendable {
    var started = false
    var deliver: Reply?
}

private let listener = OSAllocatedUnfairLock(initialState: ListenerState())

/// Transactions handed to the app and not yet finished, by ID, so `finish`
/// can find them.
private let held = OSAllocatedUnfairLock<[UInt64: Transaction]>(initialState: [:])

private func handle(_ request: PurchaseWire.Request) async -> PurchaseWire.Response {
    do {
        switch request.operation {
        case .product:
            guard let product = try await Product.products(for: [request.productID]).first else { return .init(.done) }
            return .init(.done, product: await PurchaseWire.Product(product))
        case .purchase:
            return try await purchase(request)
        case .entitlement:
            return .init(.done, entitlement: await entitlement(request.productID))
        case .restore:
            try await AppStore.sync()
            return .init(.done)
        case .finish:
            await finish(request.transactionID)
            return .init(.done)
        case .manage:
            try await manage()
            return .init(.done)
        }
    } catch {
        log.notice("\(request.operation.rawValue, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        return .init(outcome(for: error))
    }
}

private func outcome(for error: any Error) -> PurchaseWire.Outcome {
    if let error = error as? StoreKitError {
        switch error {
        case .userCancelled: return .cancelled
        case .networkError: return .offline
        default: return .failed
        }
    }
    if let error = error as? Product.PurchaseError, case .purchaseNotAllowed = error { return .notAllowed }
    return .failed
}

private func purchase(_ request: PurchaseWire.Request) async throws -> PurchaseWire.Response {
    guard let token = request.accountToken,
          let product = try await Product.products(for: [request.productID]).first else { return .init(.failed) }
    let options: Set<Product.PurchaseOption> = [.appAccountToken(token)]
    let result = try await buy(product, options: options)
    switch result {
    case .success(let verification):
        guard case .verified(let transaction) = verification else {
            log.notice("purchase unverified")
            return .init(.unverified)
        }
        held.withLock { $0[transaction.id] = transaction }
        return .init(.purchased, transaction: PurchaseWire.Transaction(transaction, signed: verification.jwsRepresentation))
    case .pending:
        return .init(.pending)
    case .userCancelled:
        return .init(.cancelled)
    @unknown default:
        return .init(.failed)
    }
}

/// Shows the App Store's confirmation over the app's scene or window, as
/// Apple asks of UIKit and AppKit apps; with none on screen (a test host),
/// without one.
@MainActor
private func buy(_ product: Product, options: Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult {
    #if canImport(UIKit)
    if let scene = activeScene() { return try await product.purchase(confirmIn: scene, options: options) }
    #else
    if let window = activeWindow() { return try await product.purchase(confirmIn: window, options: options) }
    #endif
    return try await product.purchase(options: options)
}

private func entitlement(_ productID: String) async -> PurchaseWire.Entitlement? {
    var latest: (Transaction, String)?
    for await result in Transaction.currentEntitlements {
        guard case .verified(let transaction) = result, transaction.productID == productID else { continue }
        if latest.map({ transaction.purchaseDate > $0.0.purchaseDate }) ?? true {
            latest = (transaction, result.jwsRepresentation)
        }
    }
    guard let (transaction, signed) = latest else { return nil }
    return PurchaseWire.Entitlement(transaction: PurchaseWire.Transaction(transaction, signed: signed),
                                    willAutoRenew: await willAutoRenew(transaction))
}

/// Whether the subscription `transaction` belongs to renews, from its
/// renewal information; nil when StoreKit has none.
private func willAutoRenew(_ transaction: Transaction) async -> Bool? {
    guard let statuses = try? await Product.products(for: [transaction.productID]).first?.subscription?.status else { return nil }
    for status in statuses {
        guard case .verified(let renewal) = status.renewalInfo, case .verified(let current) = status.transaction,
              current.originalID == transaction.originalID else { continue }
        return renewal.willAutoRenew
    }
    return nil
}

private func finish(_ id: UInt64?) async {
    guard let id else { return }
    if let transaction = held.withLock({ $0.removeValue(forKey: id) }) {
        await transaction.finish()
        return
    }
    for await result in Transaction.unfinished {
        guard case .verified(let transaction) = result, transaction.id == id else { continue }
        await transaction.finish()
        return
    }
}

/// The system's sheet for managing subscriptions. The Mac's
/// `showManageSubscriptions(from:)` needs macOS 27.3 and an SDK that has it;
/// until the build uses one, the Mac opens the App Store's subscriptions page
/// instead, the same list in the reader's account.
@MainActor
private func manage() async throws {
    #if canImport(UIKit)
    guard let scene = activeScene() else { throw StoreKitError.unknown }
    try await AppStore.showManageSubscriptions(in: scene)
    #else
    guard let page = URL(string: "https://apps.apple.com/account/subscriptions") else { return }
    NSWorkspace.shared.open(page)
    #endif
}

#if canImport(UIKit)
@MainActor
private func activeScene() -> UIWindowScene? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
}
#else
@MainActor
private func activeWindow() -> NSWindow? {
    let app = NSApplication.shared
    return app.keyWindow ?? app.mainWindow ?? app.windows.first(where: \.isVisible)
}
#endif

extension PurchaseWire.Product {
    init(_ product: Product) async {
        let subscription = product.subscription
        var freeTrial: PurchaseWire.Period?
        // Apple gives an account one introductory offer per subscription
        // group, so the trial is shown only while it can still be had.
        if let offer = subscription?.introductoryOffer, offer.paymentMode == .freeTrial, await subscription?.isEligibleForIntroOffer == true {
            freeTrial = PurchaseWire.Period(offer.period)
        }
        self.init(id: product.id, displayName: product.displayName, displayPrice: Self.price(product),
                  period: (subscription?.subscriptionPeriod).flatMap(PurchaseWire.Period.init), freeTrial: freeTrial)
    }

    /// StoreKit's price in the storefront's currency, without the decimals
    /// when they are zeros: "$3", not "$3.00".
    private static func price(_ product: Product) -> String {
        var whole = Decimal(), exact = product.price
        NSDecimalRound(&whole, &exact, 0, .plain)
        guard whole == product.price else { return product.displayPrice }
        return product.price.formatted(product.priceFormatStyle.precision(.fractionLength(0)))
    }
}

extension PurchaseWire.Period {
    init?(_ period: Product.SubscriptionPeriod) {
        switch period.unit {
        case .day: self.init(unit: "day", count: period.value)
        case .week: self.init(unit: "week", count: period.value)
        case .month: self.init(unit: "month", count: period.value)
        case .year: self.init(unit: "year", count: period.value)
        @unknown default: return nil
        }
    }
}

extension PurchaseWire.Transaction {
    init(_ transaction: Transaction, signed: String) {
        self.init(id: transaction.id, originalID: transaction.originalID, productID: transaction.productID,
                  signedTransaction: signed, appAccountToken: transaction.appAccountToken,
                  purchasedAt: transaction.purchaseDate, expiresAt: transaction.expirationDate,
                  revokedAt: transaction.revocationDate, isFreeTrial: transaction.offer?.paymentMode == .freeTrial)
    }
}
