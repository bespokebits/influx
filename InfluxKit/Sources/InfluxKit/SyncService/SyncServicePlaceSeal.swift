import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

// Places go through Influx Sync sealed with a key only the reader's devices
// hold (ADR 0053). The server stores what it can't read: 64 hex digits for
// each place's ID, and an envelope it can't open.

/// The key the reader's devices seal places with: 32 random bytes, made by
/// the first device that needs it and shared through iCloud Keychain
/// (`SyncServicePlaceKeys`). The server never sees it.
public struct SyncServicePlaceKey: Codable, Sendable, Hashable {
    /// The key itself.
    public var secret: Data

    public init(secret: Data) {
        self.secret = secret
    }

    /// The 8 bytes that name the key in each envelope, so a device can tell
    /// a place sealed with another key from a damaged one.
    public var idBytes: Data {
        Data(HMACSHA256.mac(key: secret, message: Data("influx place key id".utf8)).prefix(8))
    }

    /// `idBytes` as 16 hex digits: what the carrier's state is kept under.
    public var id: String {
        idBytes.map { String(format: "%02x", $0) }.joined()
    }

    /// The key the cipher seals with: made from the secret, so the cipher
    /// and the keyed hashes never work under the same key.
    public var sealingKey: Data {
        HMACSHA256.mac(key: secret, message: Data("influx place seal".utf8))
    }

    /// The ID a record goes under on the server: a keyed hash of its name,
    /// so the server can't tell which view a place is for, and the same on
    /// every device that holds the key.
    public func placeID(for recordName: String) -> String {
        HMACSHA256.mac(key: secret, message: Data("record:\(recordName)".utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Authenticated encryption for places: AES-256-GCM in the app. InfluxKit
/// also builds on Linux, which has no CryptoKit, so it is a parameter, as
/// `OAuthCrypto` is, and Linux tests pass a fake.
public struct SyncServicePlaceCipher: Sendable {
    /// Seals `plaintext` under `key`, bound to `aad`: the nonce, the
    /// ciphertext and the tag, in that order.
    public var seal: @Sendable (_ plaintext: Data, _ key: Data, _ aad: Data) throws -> Data
    /// Opens what `seal` made; throws when the key, the data or `aad` is
    /// not the one it was sealed with.
    public var open: @Sendable (_ sealed: Data, _ key: Data, _ aad: Data) throws -> Data
    /// `count` random bytes, for a new key.
    public var randomBytes: @Sendable (Int) -> Data

    public init(seal: @escaping @Sendable (Data, Data, Data) throws -> Data,
                open: @escaping @Sendable (Data, Data, Data) throws -> Data,
                randomBytes: @escaping @Sendable (Int) -> Data) {
        self.seal = seal
        self.open = open
        self.randomBytes = randomBytes
    }
}

#if canImport(CryptoKit)
extension SyncServicePlaceCipher {
    public static let system = SyncServicePlaceCipher(
        seal: { plaintext, key, aad in
            guard let combined = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), authenticating: aad).combined else {
                throw SyncServicePlaceSeal.Failure.unsealable
            }
            return combined
        },
        open: { sealed, key, aad in
            try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: SymmetricKey(data: key), authenticating: aad)
        },
        randomBytes: { count in
            var generator = SystemRandomNumberGenerator()
            return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        }
    )
}
#endif

/// How a sync record is sealed for Influx Sync: one byte of version (1),
/// the 8 bytes that name the key, then what the cipher made of the record,
/// bound to the place's ID so the server can't move one place's envelope
/// to another's ID.
public enum SyncServicePlaceSeal {
    public enum Failure: Error, Hashable {
        /// The cipher couldn't seal.
        case unsealable
        /// Not an envelope this build reads: another version, or too short.
        case unknownForm
        /// Sealed with another key.
        case otherKey
        /// The key fit but it didn't open: damaged, or moved to another ID.
        case unopenable
        /// It opened, but isn't a record of the place ID it came under.
        case notThisPlace
    }

    static let version: UInt8 = 1

    /// What is sealed: the record, as the device holds it.
    private struct Contents: Codable {
        var type: SyncRecordType
        var key: String
        var payload: Data
    }

    /// `record` sealed under `key`, for the ID `key` gives it.
    public static func seal(_ record: SyncRecord, key: SyncServicePlaceKey, cipher: SyncServicePlaceCipher) throws -> SealedRecord {
        let id = key.placeID(for: record.name)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let contents = try encoder.encode(Contents(type: record.type, key: record.key, payload: record.payload))
        var envelope = Data([version])
        envelope.append(key.idBytes)
        envelope.append(try cipher.seal(contents, key.sealingKey, Data(id.utf8)))
        return SealedRecord(id: id, sealed: envelope)
    }

    /// The record sealed in `sealed`, which came under `id`.
    public static func open(_ sealed: Data, id: String, key: SyncServicePlaceKey, cipher: SyncServicePlaceCipher) throws -> SyncRecord {
        let bytes = Array(sealed)
        guard bytes.count > 9, bytes[0] == version else { throw Failure.unknownForm }
        guard Data(bytes[1..<9]) == key.idBytes else { throw Failure.otherKey }
        let contents: Contents
        do {
            let opened = try cipher.open(Data(bytes[9...]), key.sealingKey, Data(id.utf8))
            contents = try JSONDecoder().decode(Contents.self, from: opened)
        } catch {
            throw Failure.unopenable
        }
        let record = SyncRecord(type: contents.type, key: contents.key, payload: contents.payload)
        guard key.placeID(for: record.name) == id else { throw Failure.notThisPlace }
        return record
    }

    /// A record sealed, with the ID it goes under.
    public struct SealedRecord: Sendable, Hashable {
        public var id: String
        public var sealed: Data
    }
}

/// Where the place key is kept: in the keychain, under one account, in a
/// service that goes to iCloud Keychain in a build that syncs, so every
/// device of the reader finds the same key.
public struct SyncServicePlaceKeys: Sendable {
    public static let account = "place-key"

    public let store: any CredentialStore
    public let cipher: SyncServicePlaceCipher

    public init(store: any CredentialStore, cipher: SyncServicePlaceCipher) {
        self.store = store
        self.cipher = cipher
    }

    /// The key: the one kept, or a new one, kept now. Two devices that make
    /// one at once each keep their own until iCloud Keychain settles on
    /// one; places either sealed meanwhile can't be opened by the other,
    /// and iCloud carries them (ADR 0053).
    public func key() throws -> SyncServicePlaceKey {
        if let kept = try store.load(SyncServicePlaceKey.self, for: Self.account), kept.secret.count == 32 {
            return kept
        }
        let key = SyncServicePlaceKey(secret: cipher.randomBytes(32))
        try store.save(key, for: Self.account)
        return key
    }
}

/// HMAC-SHA-256 (RFC 2104) over `RecordNameHash`, for place IDs and the
/// key's ID. Platform-free, so the same IDs come out on Linux.
enum HMACSHA256 {
    static func mac(key: Data, message: Data) -> Data {
        var block = key.count > 64 ? RecordNameHash.digest(key) : Array(key)
        block += [UInt8](repeating: 0, count: 64 - block.count)
        let inner = RecordNameHash.digest(block.map { $0 ^ 0x36 } + Array(message))
        return Data(RecordNameHash.digest(block.map { $0 ^ 0x5c } + inner))
    }
}
