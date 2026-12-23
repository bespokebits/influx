// The messages between the app and the InfluxPurchases framework (ADR 0051).
// The framework links StoreKit and the app doesn't, so StoreKit stays out of
// launch; they speak through two C functions that pass this JSON. This one
// file is compiled into both, so the two sides read the same shapes. The
// app turns them into InfluxKit's types (`StoreKitSubscriptions`), which the
// framework must not link: the app links InfluxKit statically.
import Foundation

enum PurchaseWire {
    enum Operation: String, Codable, Sendable {
        /// The product: name, price, period and free trial.
        case product
        /// Buys the product with `accountToken` as its `appAccountToken`.
        case purchase
        /// The product's latest transaction in `Transaction.currentEntitlements`.
        case entitlement
        /// `AppStore.sync()`.
        case restore
        /// `Transaction.finish()` of `transactionID`.
        case finish
        /// The system's sheet for managing subscriptions.
        case manage
    }

    struct Request: Codable, Sendable {
        var operation: Operation
        var productID: String
        var accountToken: UUID?
        var transactionID: UInt64?
    }

    struct Period: Codable, Sendable {
        /// `day`, `week`, `month` or `year`.
        var unit: String
        var count: Int
    }

    struct Product: Codable, Sendable {
        var id: String
        var displayName: String
        var displayPrice: String
        /// Nil for a product that isn't a subscription.
        var period: Period?
        /// The free trial, only while this Apple Account can start it.
        var freeTrial: Period?
    }

    struct Transaction: Codable, Sendable {
        var id: UInt64
        var originalID: UInt64
        var productID: String
        var signedTransaction: String
        var appAccountToken: UUID?
        var purchasedAt: Date
        var expiresAt: Date?
        var revokedAt: Date?
        var isFreeTrial: Bool
    }

    struct Entitlement: Codable, Sendable {
        var transaction: Transaction
        var willAutoRenew: Bool?
    }

    /// How a request ended.
    enum Outcome: String, Codable, Sendable {
        /// It did what was asked; for `product`, `product` is set when the
        /// App Store has it, and for `entitlement`, `entitlement` when there
        /// is one.
        case done
        /// A purchase, verified: `transaction` is set.
        case purchased
        /// A purchase waits for approval.
        case pending
        /// The reader closed the App Store's sheet or prompt.
        case cancelled
        /// A purchase StoreKit couldn't verify.
        case unverified
        /// This device doesn't allow purchases.
        case notAllowed
        /// The App Store wasn't reached.
        case offline
        case failed
    }

    struct Response: Codable, Sendable {
        var outcome: Outcome
        var product: Product?
        var transaction: Transaction?
        var entitlement: Entitlement?

        init(_ outcome: Outcome, product: Product? = nil, transaction: Transaction? = nil, entitlement: Entitlement? = nil) {
            self.outcome = outcome
            self.product = product
            self.transaction = transaction
            self.entitlement = entitlement
        }
    }

    static func encode<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return (try? encoder.encode(value)) ?? Data()
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(type, from: data)
    }
}
