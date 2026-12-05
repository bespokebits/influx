import Foundation

/// Which feed addresses Influx Sync takes in `PUT /v1/feeds`, and the one
/// form it keeps each in. The app and the server both apply it, so a device
/// knows which of its feeds the server fetches (the rest it keeps fetching
/// itself) and finds its own source again from `Served.feed`.
///
/// A device may follow a feed on its own network, such as one a home server
/// makes (`FeedDestinations`). The server can't reach that network and must
/// never fetch inside its own, so it serves only feeds at a public name:
///
/// - `http` or `https`, nothing else;
/// - no user or password in the address;
/// - the scheme's own port, written or not;
/// - a host that is a public name (`PublicAddress.isPublicName`): dotted
///   ASCII ending in an alphabetic label, and not a local name. Every IP
///   address, in any spelling, fails this.
///
/// An accepted address is kept as `RSSSubscriptions` keeps a new
/// subscription's: https, lower-case scheme and host, no fragment, and `/`
/// for an empty path. The host also loses a final dot and the port its
/// scheme implies.
public enum SyncServiceFeedAddress {
    /// The longest address taken, in UTF-8 bytes.
    public static let maximumLength = 2_048
    /// The most feeds one reader's list may hold.
    public static let maximumCount = 500

    /// Why an address isn't taken.
    public enum Refusal: Error, Sendable, Hashable {
        /// Longer than `maximumLength` bytes. The server answers the whole
        /// list with `bad_request`.
        case tooLong
        /// Not an http or https address with a host. The server answers the
        /// whole list with `bad_request`.
        case malformed
        /// A well-formed address the server doesn't fetch: on a private or
        /// local name, an IP address, another port, or with a password. The
        /// server leaves it out of the list and takes the rest; the device
        /// goes on fetching it itself.
        case notServed
    }

    /// `address` in the form the server keeps and serves it under, or why
    /// it isn't taken.
    public static func normalized(_ address: String) throws(Refusal) -> String {
        guard address.utf8.count <= maximumLength else { throw .tooLong }
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty
        else { throw .malformed }
        guard components.user == nil, components.password == nil else { throw .notServed }
        if let port = components.port, port != (scheme == "https" ? 443 : 80) { throw .notServed }
        guard PublicAddress.isPublicName(host) else { throw .notServed }

        // The scheme's own port and a final dot say nothing; with them gone
        // the address is one RSSSubscriptions would keep.
        var plain = components
        plain.port = nil
        if host.hasSuffix(".") { plain.host = String(host.dropLast()) }
        guard let written = plain.string, let url = RSSSubscriptions.normalize(written),
              url.host.map(PublicAddress.isPublicName) == true
        else { throw .malformed }
        return url.absoluteString
    }
}
