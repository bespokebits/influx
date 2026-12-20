import InfluxAddressPolicy
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Whether an address is on the public internet. Lookups are started by
/// whatever links a post contains, so they must never reach the reader's
/// own device or network. Public so the sync server judges the addresses it
/// fetches by the same table (its `AddressGuard`).
public enum PublicAddress {
    /// A host name that could be public: dotted, plain ASCII, ending in an
    /// alphabetic top-level label, and not a reserved local name. IP
    /// literals in any spelling fail this, since their last label is
    /// numeric or they contain a colon.
    public static func isPublicName(_ host: String) -> Bool {
        AddressPolicy.isPublicName(host)
    }

    public static func isPublic(_ address: [UInt8]) -> Bool {
        AddressPolicy.isPublic(address)
    }

    static func parse(_ text: String) -> [UInt8]? {
        var literal = text
        if literal.hasPrefix("["), literal.hasSuffix("]") {
            literal = String(literal.dropFirst().dropLast())
        }
        if let zone = literal.firstIndex(of: "%"), literal.contains(":") {
            literal = String(literal[..<zone])
        }
        return AddressPolicy.parse(literal)
    }

    /// The addresses `host` resolves to, or nil when it doesn't resolve.
    /// Blocks while it waits for DNS.
    public static func addresses(of host: String) -> [[UInt8]]? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(first) }
        var found: [[UInt8]] = []
        var node: UnsafeMutablePointer<addrinfo>? = first
        while let info = node {
            if let address = info.pointee.ai_addr {
                switch info.pointee.ai_family {
                case AF_INET:
                    address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                        found.append(withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) })
                    }
                case AF_INET6:
                    address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                        found.append(withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) })
                    }
                default:
                    break
                }
            }
            node = info.pointee.ai_next
        }
        return found
    }
}

/// Resolves host names for `MediaResolver`, so tests can answer without DNS.
struct AddressLookup: Sendable {
    var resolve: @Sendable (String) async -> [[UInt8]]?

    /// The system resolver, off the calling thread.
    static let system = AddressLookup { host in
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: PublicAddress.addresses(of: host))
            }
        }
    }
}
