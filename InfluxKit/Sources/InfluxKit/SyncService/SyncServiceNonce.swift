import Foundation

/// The nonce of one Sign in with Apple request for Influx Sync
/// (`docs/sync-contract.md`, "The nonce"). The app gives Apple `hashed` as
/// the request's nonce, so the identity token's `nonce` claim is that hash,
/// and sends `value`, in the clear, to the server, which hashes it again
/// and compares. A new one for every request.
public struct SyncServiceNonce: Sendable, Hashable {
    /// The nonce in the clear: what `SessionRequest.nonce` and
    /// `ReaderDeletion.nonce` carry.
    public let value: String

    public init(value: String) {
        self.value = value
    }

    /// What Sign in with Apple is given as the request's nonce: the
    /// lowercase hexadecimal SHA-256 of `value`'s UTF-8 bytes.
    public var hashed: String { Self.hash(value) }

    /// The lowercase hexadecimal SHA-256 of `text`'s UTF-8 bytes, 64
    /// digits, as the server computes it.
    public static func hash(_ text: String) -> String {
        RecordNameHash.hex(text.utf8)
    }

    /// How many random bytes a new nonce holds. As base64url text that is
    /// 43 characters, inside the contract's 16 to 256 bytes.
    public static let randomBytes = 32

    /// A new nonce: `randomBytes` bytes from the system's random number
    /// generator, written as base64url text.
    public static func random() -> SyncServiceNonce {
        var generator = SystemRandomNumberGenerator()
        return random(using: &generator)
    }

    /// A new nonce from `generator`, for tests.
    public static func random(using generator: inout some RandomNumberGenerator) -> SyncServiceNonce {
        let bytes = Data((0..<randomBytes).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        return SyncServiceNonce(value: bytes.base64URLEncoded)
    }
}
