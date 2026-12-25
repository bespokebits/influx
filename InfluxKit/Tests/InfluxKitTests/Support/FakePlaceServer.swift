import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import InfluxKit

/// A stand-in for Influx Sync's places (`/v1/places`), keeping the
/// contract's rules: a save is taken only with the tag of the copy the
/// server holds, a deletion always is, and the list is read after a cursor
/// in the order of the changes. It keeps every body it was sent, to check
/// that nothing in them is readable.
final class FakePlaceServer: @unchecked Sendable {
    static let origin = URL(string: "https://sync.example.com")!

    private struct Row {
        var sealed: Data?
        var tag: Int
        var seq: Int
    }

    private let lock = NSLock()
    private var rows: [String: Row] = [:]
    private var seq = 0
    private let returnsCursors: Bool

    init(returnsCursors: Bool = false) {
        self.returnsCursors = returnsCursors
    }

    private var tagCounter = 0
    private var _bodies: [Data] = []
    private var _puts = 0
    private var _requests = 0
    private var _lapsed = false
    private var _onChange: (@Sendable () -> Void)?

    /// Every request body and answer body, oldest first.
    var bodies: [Data] { lock.withLock { _bodies } }
    /// How many requests came, answered or refused.
    var requests: Int { lock.withLock { _requests } }
    /// How many `PUT /v1/places` came.
    var puts: Int { lock.withLock { _puts } }
    /// The places the server holds, by ID; deleted ones aren't here.
    var held: [String: Data] { lock.withLock { rows.compactMapValues(\.sealed) } }
    /// While true, the place routes answer 403 `subscription_required`.
    var lapsed: Bool {
        get { lock.withLock { _lapsed } }
        set { lock.withLock { _lapsed = newValue } }
    }
    /// Runs after a `PUT` changed something, as the server sends
    /// `place.changed`.
    func onChange(_ action: (@Sendable () -> Void)?) { lock.withLock { _onChange = action } }

    var http: FakeHTTPClient {
        FakeHTTPClient { [self] request in try answer(request) }
    }

    /// A client for `session` on this server.
    func client(_ sessions: any SyncServiceSessionProvider) -> SyncServiceClient {
        SyncServiceClient(server: Self.origin, sessions: sessions, http: http)
    }

    private func answer(_ request: URLRequest) throws -> FakeHTTPClient.Response {
        lock.withLock { _requests += 1 }
        guard request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true else {
            return .init(status: 401, text: #"{"error":"unauthorized"}"#)
        }
        let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        guard components.path == SyncServiceContract.Path.places else { return .init(status: 404, text: #"{"error":"not_found"}"#) }
        if lapsed { return .init(status: 403, text: #"{"error":"subscription_required"}"#) }
        switch request.httpMethod ?? "GET" {
        case "PUT":
            let body = request.httpBody ?? Data()
            let changes = try SyncServiceCoding.decoder().decode(SealedPlaceChanges.self, from: body)
            guard changes.save.count + changes.delete.count <= SyncServiceContract.PlaceLimit.changes,
                  changes.save.allSatisfy({ SyncServiceContract.PlaceLimit.isID($0.id) && $0.sealed.count <= SyncServiceContract.PlaceLimit.sealedBytes }),
                  changes.delete.allSatisfy(SyncServiceContract.PlaceLimit.isID)
            else { return .init(status: 400, text: #"{"error":"bad_request"}"#) }
            let (result, changed) = lock.withLock { apply(changes) }
            let answer = try SyncServiceCoding.encoder().encode(result)
            lock.withLock {
                _puts += 1
                _bodies += [body, answer]
            }
            if changed { lock.withLock { _onChange }?() }
            return .init(status: 200, headers: ["Content-Type": "application/json"], body: answer)
        default:
            let after = components.queryItems?.first { $0.name == "after" }?.value.flatMap(Int.init) ?? 0
            let limit = components.queryItems?.first { $0.name == "limit" }?.value.flatMap(Int.init) ?? 200
            let page = lock.withLock { () -> SealedPlacePage in
                let changed = rows.filter { $0.value.seq > after }.sorted { $0.value.seq < $1.value.seq }.prefix(limit)
                return SealedPlacePage(
                    places: changed.compactMap { id, row in row.sealed.map { SealedPlace(id: id, sealed: $0, tag: String(row.tag)) } },
                    deleted: changed.filter { $0.value.sealed == nil }.map(\.key),
                    next: String(changed.last?.value.seq ?? after))
            }
            let body = try SyncServiceCoding.encoder().encode(page)
            lock.withLock { _bodies.append(body) }
            return .init(status: 200, headers: ["Content-Type": "application/json"], body: body)
        }
    }

    private func apply(_ changes: SealedPlaceChanges) -> (SealedPlaceResult, Bool) {
        let previous = seq
        var result = SealedPlaceResult()
        var changed = false
        for save in changes.save {
            let row = rows[save.id]
            if let tag = save.tag {
                guard let row, let sealed = row.sealed else {
                    result.unknown.append(save.id)
                    continue
                }
                guard tag == String(row.tag) else {
                    result.conflicts.append(SealedPlace(id: save.id, sealed: sealed, tag: String(row.tag)))
                    continue
                }
            } else if let row, let sealed = row.sealed {
                result.conflicts.append(SealedPlace(id: save.id, sealed: sealed, tag: String(row.tag)))
                continue
            }
            seq += 1
            tagCounter += 1
            rows[save.id] = Row(sealed: save.sealed, tag: tagCounter, seq: seq)
            result.saved.append(.init(id: save.id, tag: String(tagCounter)))
            changed = true
        }
        for id in changes.delete {
            if rows[id]?.sealed != nil {
                seq += 1
                rows[id] = Row(sealed: nil, tag: rows[id]!.tag, seq: seq)
                changed = true
            }
            result.deleted.append(id)
        }
        if returnsCursors, changes.delete.isEmpty, !changes.save.isEmpty, result.saved.count == changes.save.count {
            result.advance = .init(previous: String(previous), next: String(seq))
        }
        return (result, changed)
    }
}

extension SyncServicePlaceCipher {
    /// A stand-in for AES-GCM on Linux: a keystream from SHA-256 of the
    /// key and a counting nonce, and a 16-byte tag over the nonce, the
    /// data and `aad`, so another key, damage or another ID fails to open.
    /// Not encryption to rely on: tests only.
    static func fake() -> SyncServicePlaceCipher {
        let nonces = NonceCounter()
        return SyncServicePlaceCipher(
            seal: { plaintext, key, aad in
                let nonce = nonces.next()
                let body = xor(plaintext, key: key, nonce: nonce)
                return nonce + body + tag(nonce + body + aad, key: key)
            },
            open: { sealed, key, aad in
                guard sealed.count >= 28 else { throw SyncServicePlaceSeal.Failure.unopenable }
                let nonce = sealed.prefix(12), body = sealed.dropFirst(12).dropLast(16), mac = sealed.suffix(16)
                guard Data(mac) == tag(Data(nonce) + Data(body) + aad, key: key) else { throw SyncServicePlaceSeal.Failure.unopenable }
                return xor(Data(body), key: key, nonce: Data(nonce))
            },
            randomBytes: { count in Data((0..<count).map { _ in UInt8.random(in: .min ... .max) }) }
        )
    }

    private static func xor(_ data: Data, key: Data, nonce: Data) -> Data {
        var out = Data()
        var block = 0
        while out.count < data.count {
            out += RecordNameHash.digest(Array(key) + Array(nonce) + [UInt8(truncatingIfNeeded: block)])
            block += 1
        }
        return Data(zip(data, out).map { $0 ^ $1 })
    }

    private static func tag(_ data: Data, key: Data) -> Data {
        Data(HMACSHA256.mac(key: key, message: data).prefix(16))
    }
}

private final class NonceCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    func next() -> Data {
        lock.withLock {
            value += 1
            return Data(withUnsafeBytes(of: value.bigEndian) { Array($0) } + [0, 0, 0, 0])
        }
    }
}

extension SyncServicePlaceKey {
    /// A key of 32 bytes of `byte`.
    static func test(_ byte: UInt8 = 7) -> SyncServicePlaceKey {
        SyncServicePlaceKey(secret: Data(repeating: byte, count: 32))
    }
}

extension SyncServicePlaceKeys {
    /// Keys kept in memory, holding `key` when given.
    static func test(_ key: SyncServicePlaceKey? = .test()) -> SyncServicePlaceKeys {
        let store = InMemoryCredentialStore()
        if let key { try? store.save(key, for: SyncServicePlaceKeys.account) }
        return SyncServicePlaceKeys(store: store, cipher: .fake())
    }
}
