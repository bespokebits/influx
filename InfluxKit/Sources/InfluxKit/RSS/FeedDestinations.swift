import Foundation

/// Where a feed fetch may go.
///
/// A reader may subscribe to a feed on their own network, such as one a
/// home server makes, so an address the reader gave is fetched wherever
/// it is. What a reader didn't give is an address a public feed or page
/// names: a redirect, a feed a page advertises, a move. Those could point
/// a fetch at the reader's own device or network, and show what answers
/// there, or tell the public server that something did. So a fetch never
/// goes from a public address to one that isn't.
///
/// An address is public when its name is (`PublicAddress.isPublicName`)
/// and, where a fetch is sent on to another host, when every address the
/// name resolves to is public too (`MediaResolver.destination`). That
/// stops a name that looks public and resolves inside the reader's
/// network. It is a check, not a pin: URLSession resolves the name again
/// to connect, so a name whose answer changes between the two is not
/// stopped here, as it is for lookups, which connect to the address they
/// checked (`MediaResolver`, ADR 0012). Such a name still has to prove
/// itself with a certificate, since every fetch is https.
enum FeedDestinations {
    /// Whether `url` is at a public name: not an IP address, a single
    /// label or a local name.
    static func isPublic(_ url: URL) -> Bool {
        url.host.map(PublicAddress.isPublicName) ?? false
    }

    /// Whether an answer from `from` may send a fetch on to `to`, as a
    /// redirect or as a feed a page advertises: over https only, and
    /// anywhere but from a public address to one that isn't.
    ///
    /// `from` is judged by its name alone. It has just answered, and what
    /// its name resolves to now is for its owner to say, so a name can't
    /// make itself private to be let further in. A server may always send
    /// a fetch back to its own host, which is no new place to go; any
    /// other host a public address names is resolved with `resolver`.
    /// Throws `ConnectorError.offline` when that name gives no address:
    /// the fetch could get no answer there either, and nothing is sent.
    static func mayFollow(from: URL, to: URL, resolver: MediaResolver) async throws -> Bool {
        guard to.scheme?.lowercased() == "https" else { return false }
        guard isPublic(from) else { return true }
        guard isPublic(to) else { return false }
        if let host = to.host?.lowercased(), host == from.host?.lowercased() { return true }
        switch await resolver.destination(of: to) {
        case .publicInternet: return true
        case .elsewhere: return false
        case .unresolved: throw ConnectorError.offline
        }
    }

    /// Whether `source` may be fetched at `url`, its address now. Its ID
    /// holds the address it was first added at, and the address now is
    /// held to that one as a redirect would be (`mayFollow`): a feed added
    /// at a public address is never fetched at one that isn't. An address
    /// like that was not the reader's choice, but a move saved before
    /// moves were checked, or a name that has come to resolve elsewhere
    /// since. A feed still at the host the reader gave is not asked about.
    static func mayFetch(_ source: Source, at url: URL, resolver: MediaResolver) async throws -> Bool {
        guard let first = RSSSubscriptions.firstAddress(of: source) else { return true }
        return try await mayFollow(from: first, to: url, resolver: resolver)
    }

    /// What a fetch fails with when it isn't sent for this reason.
    static let refused = ConnectorError.badResponse("a public feed at an address that isn't public")
}
