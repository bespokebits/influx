import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Learns what a row needs before it is stored: the size of an
/// image the service gave no size for, and a link card for a post whose
/// service sent none. Connectors call it while fetching. Every lookup is
/// short and gives up quietly, so the row is stored without the card or
/// the image rather than later changing height.
public actor MediaResolver {
    /// How long one lookup may take in all, redirects and DNS included.
    static let timeout: Duration = .seconds(5)
    /// How long a thread waits for the sizes and card of a post around the
    /// one it was opened on. They are never stored, so one whose link is
    /// slow shows without.
    static let threadTimeout: Duration = .milliseconds(1_500)
    /// Pages are only read up to here; the tags are in the head.
    static let pageLimit = 256 * 1024
    /// Lookups remembered, so a link shared by many posts is fetched once.
    static let cacheLimit = 2_000
    /// Pictures sized at once. A refresh can bring a hundred that need it,
    /// and on a thin line they share it: asked for all together, none is
    /// whole by its deadline, and each row is stored without its picture.
    static let sizesAtOnce = 8
    /// Redirects followed before a lookup gives up.
    static let redirectLimit = 5

    private let client: any HTTPClient
    private let addresses: AddressLookup
    private let timeout: Duration
    // A page that declares no icon is a useful answer. A page we couldn't
    // reach, or whose server was busy, isn't, and a card missing its picture
    // can still show its title.
    private struct Metadata<Value: Sendable>: Sendable {
        var value: Value?
        var retry = false
    }

    private final class Cache<Value: Sendable> {
        var tasks: [String: Task<Metadata<Value>, Never>] = [:]
    }

    private let sizes = Cache<Size>()
    private let cards = Cache<Item.LinkCard>()
    private let plainCards = Cache<Item.LinkCard>()
    private let icons = Cache<String>()
    /// Size lookups under way, and those waiting for a turn, first come first.
    private var sizing = 0
    private var waitingToSize: [(id: Int, turn: CheckedContinuation<Void, Never>)] = []
    private var lastWaiter = 0
    /// When each picture being sized got its turn.
    private var turnBegan: [String: ContinuousClock.Instant] = [:]

    private struct Fetched: Sendable {
        var data: Data
        var url: URL
        var response: HTTPURLResponse
    }

    struct Size: Hashable {
        var width: Int
        var height: Int
    }

    public init(client: any HTTPClient) {
        self.init(client: client, addresses: .system)
    }

    init(client: any HTTPClient, addresses: AddressLookup, timeout: Duration = MediaResolver.timeout) {
        self.client = client
        self.addresses = addresses
        self.timeout = timeout
    }

    /// `media` with every entry sized: an entry without a size is sized
    /// from its image's first bytes, and left out if that fails. Videos are
    /// sized from their preview image.
    func sized(_ media: [UnsizedMedia]) async -> [Item.Media] {
        var result: [Item.Media] = []
        for entry in media {
            if let sized = entry.sized {
                result.append(sized)
                continue
            }
            guard let probe = entry.kind == .image ? entry.url : entry.previewURL,
                  let size = await imageSize(at: probe),
                  let sized = Item.Media(kind: entry.kind, url: entry.url, previewURL: entry.previewURL,
                                         width: size.width, height: size.height, altText: entry.altText) else { continue }
            result.append(sized)
        }
        return result
    }

    /// The card for `url`: its Open Graph title, site, description and
    /// image, or the
    /// page's `<title>`. Nil for a page that can't be fetched or has no
    /// title.
    public func card(for url: String) async -> Item.LinkCard? {
        await cached(url, in: cards) { await self.fetchCard(url) }.value
    }

    /// The card for `url` for a view that shows no card's picture, such as
    /// a thread: the page is read, and no size is looked up.
    func cardWithoutPicture(for url: String) async -> Item.LinkCard? {
        if let lookup = cards.tasks[url] { return await lookup.value.value }
        return await cached(url, in: plainCards) { await self.fetchCard(url, sizingPicture: false) }.value
    }

    /// The icon the page at `url` declares for its site (`SiteIcon`), or
    /// nil for a page that can't be fetched or declares none worth showing.
    /// Remembered, so each site's page is read once.
    func siteIcon(for url: String) async -> String? {
        await cached(url, in: icons) {
            switch await self.html(url) {
            case .unanswered, .busy: return Metadata(retry: true)
            case .refused: return Metadata()
            case .fetched(let page):
                return Metadata(value: SiteIcon.parse(String(decoding: page.data, as: UTF8.self), at: page.url))
            }
        }.value
    }

    func imageSize(at url: String) async -> Size? {
        await sizeLookup(url).value
    }

    private func sizeLookup(_ url: String) async -> Metadata<Size> {
        await cached(url, in: sizes) { await self.sizeInTurn(url) }
    }

    /// The deadline starts with the lookup's turn, not while it waits.
    private func sizeInTurn(_ url: String) async -> Metadata<Size> {
        await takeTurn()
        turnBegan[url] = .now
        defer {
            turnBegan[url] = nil
            endTurn()
        }
        return await withDeadline(timeout) { await self.fetchSize(url) } ?? Metadata(retry: true)
    }

    /// The size of a card's picture, or nil once `budget` is spent. Only time
    /// since the lookup's turn came counts, so a card in a long queue isn't
    /// kept without its picture.
    private func cardSize(at url: String, within budget: Duration) async -> Metadata<Size>? {
        guard budget > .zero else { return nil }
        var wait = budget
        while wait > .zero {
            if let answer = await withDeadline(wait, { await self.sizeLookup(url) }) { return answer }
            if Task.isCancelled { return nil }
            // Still waiting: the budget hasn't started.
            guard let began = turnBegan[url] else {
                wait = max(budget, .milliseconds(100))
                continue
            }
            wait = ContinuousClock.now.duration(to: began.advanced(by: budget))
        }
        return nil
    }

    /// Waits for one of the `sizesAtOnce` turns, for at most two deadlines:
    /// a host that never answers must not hold up everyone's rows, so a
    /// lookup that has waited that long goes ahead with the others.
    private func takeTurn() async {
        guard sizing >= Self.sizesAtOnce else {
            sizing += 1
            return
        }
        lastWaiter += 1
        let id = lastWaiter, longest = timeout * 2
        await withCheckedContinuation { turn in
            waitingToSize.append((id, turn))
            Task {
                try? await Task.sleep(for: longest)
                guard let index = waitingToSize.firstIndex(where: { $0.id == id }) else { return }
                startWaiter(at: index)
            }
        }
    }

    private func endTurn() {
        sizing -= 1
        if sizing < Self.sizesAtOnce, !waitingToSize.isEmpty { startWaiter(at: 0) }
    }

    private func startWaiter(at index: Int) {
        sizing += 1
        waitingToSize.remove(at: index).turn.resume()
    }

    /// The first `limit` bytes of `url`, held to the same rules as every
    /// lookup: https to public addresses only, connected to the address
    /// that was checked, each redirect checked again. For the app's image
    /// loading, which shows images from links other people posted. Nil on
    /// any failure or after `timeout`; not cached here.
    public func fetch(_ url: String, upTo limit: Int, timeout: Duration) async -> Data? {
        guard let target = URL(string: url) else { return nil }
        return await withDeadline(timeout) {
            await self.get(target, limit: limit, headers: ["Accept": "image/*,video/*;q=0.8"], timeout: timeout)?.data
        }
    }

    /// Like `fetch(_:upTo:timeout:)`, for an author's picture drawn at
    /// `pixels`: from the smaller copy its service keeps when there is one
    /// (`BlueskyPicture`), and from `url` when that brings no picture.
    public func avatar(_ url: String, pixels: Int, upTo limit: Int, timeout: Duration) async -> Data? {
        if let small = BlueskyPicture.small(url, pixels: pixels) {
            if let data = await fetch(small, upTo: limit, timeout: timeout), ImageSize.parse(data) != nil { return data }
            guard !Task.isCancelled else { return nil }
        }
        return await fetch(url, upTo: limit, timeout: timeout)
    }

    /// Like `fetch(_:upTo:timeout:)`, for a player reading a video in
    /// pieces: asks for `range` of the file (or all of it when nil) and
    /// says what came back. A server that ignores ranges answers 200 with
    /// the file from its start.
    public func fetch(_ url: String, bytes range: ClosedRange<Int>?, upTo limit: Int, timeout: Duration) async -> RangedResponse? {
        guard let target = URL(string: url), range.map({ $0.lowerBound >= 0 }) ?? true else { return nil }
        var headers = ["Accept": "video/*,image/*;q=0.8"]
        if let range {
            headers["Range"] = "bytes=\(range.lowerBound)-\(range.upperBound)"
        }
        let request = headers
        guard let fetched = await withDeadline(timeout, {
            await self.get(target, limit: limit, headers: request, timeout: timeout)
        }) else { return nil }
        let response = fetched.response
        let total = RangedResponse.totalLength(status: response.statusCode,
                                               contentLength: response.value(forHTTPHeaderField: "Content-Length"),
                                               contentRange: response.value(forHTTPHeaderField: "Content-Range"))
        return RangedResponse(data: fetched.data, statusCode: response.statusCode,
                              contentType: response.value(forHTTPHeaderField: "Content-Type"), totalLength: total)
    }

    /// The successful answer to `url` and its body, at most `limit` bytes,
    /// under the same rules as every lookup: https to public addresses
    /// only, connected to the address that was checked, each redirect
    /// checked again, and nothing sent but `headers`, `Accept-Encoding` and
    /// the user agent: no cookie, credential or referrer, since the request
    /// is written by hand and no session stores anything. For a rich post's
    /// media read straight from its source (`SammyMediaGrants`, ADR 0040).
    /// Nil on any failure or after `timeout`.
    func response(_ url: URL, headers: [String: String], upTo limit: Int, timeout: Duration) async -> (Data, HTTPURLResponse)? {
        await withDeadline(timeout) {
            guard let fetched = await self.get(url, limit: limit, headers: headers, timeout: timeout) else { return nil }
            return (fetched.data, fetched.response)
        }
    }

    /// What asking for a page came to.
    enum PageAnswer: Sendable {
        /// A successful response and its body.
        case answered(Data, HTTPURLResponse)
        /// An answer that can't be used, or an address that isn't
        /// fetched: an error status, a redirect that leads nowhere
        /// allowed, a name that resolves to a private address.
        case refused
        /// No answer at all: no network, a name that gave no address, or
        /// the deadline passed first. Worth asking again soon.
        case unanswered
    }

    /// Like `response`, telling a page that got no answer from one that
    /// was refused, so a caller can try again sooner after the first.
    func page(_ url: URL, headers: [String: String], upTo limit: Int, timeout: Duration) async -> PageAnswer {
        await withDeadline(timeout) { () async -> PageAnswer? in
            switch await self.lookup(url, limit: limit, headers: headers, timeout: timeout) {
            case .fetched(let fetched): return .answered(fetched.data, fetched.response)
            case .refused, .busy: return .refused
            case .unanswered: return .unanswered
            }
        } ?? .unanswered
    }

    private func fetchSize(_ url: String) async -> Metadata<Size> {
        guard let target = URL(string: url) else { return Metadata() }
        for length in [ImageSize.firstPrefixLength, ImageSize.prefixLength] {
            switch await lookup(target, limit: length, headers: ["Range": "bytes=0-\(length - 1)"]) {
            case .unanswered, .busy: return Metadata(retry: true)
            case .refused: return Metadata()
            case .fetched(let prefix):
                if let parsed = ImageSize.parse(prefix.data) {
                    return Metadata(value: Size(width: parsed.width, height: parsed.height))
                }
                // Only a JPEG with more bytes can say its size later.
                guard prefix.data.count == length, prefix.data.starts(with: [0xFF, 0xD8]) else { return Metadata() }
            }
        }
        return Metadata()
    }

    private func html(_ url: String) async -> Lookup {
        guard let target = URL(string: url) else { return .refused }
        return await withDeadline(timeout) {
            await self.lookup(target, limit: Self.pageLimit, headers: ["Accept": "text/html"])
        } ?? .unanswered
    }

    private func fetchCard(_ url: String, sizingPicture: Bool = true) async -> Metadata<Item.LinkCard> {
        // The page and its image share one budget, which stands still while
        // the image waits for its turn. Stop waiting for the
        // size without cancelling a lookup another caller may be using.
        let timeout = timeout
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let fetched: Fetched
        switch await html(url) {
        case .unanswered, .busy: return Metadata(retry: true)
        case .refused: return Metadata()
        case .fetched(let answer): fetched = answer
        }
        let pageURL = fetched.url
        let html = String(decoding: fetched.data, as: UTF8.self)
        guard let page = OpenGraph.parse(html, at: pageURL) else { return Metadata() }

        var image: Item.Media?
        var retry = false
        if let imageURL = page.imageURL {
            if let width = page.imageWidth, let height = page.imageHeight {
                image = Item.Media(kind: .image, url: imageURL, width: width, height: height, altText: page.imageAlt)
            } else if sizingPicture {
                let remaining = ContinuousClock.now.duration(to: deadline)
                let answer = await cardSize(at: imageURL, within: remaining)
                retry = answer?.retry ?? true
                if let size = answer?.value {
                    image = Item.Media(kind: .image, url: imageURL, width: size.width, height: size.height, altText: page.imageAlt)
                }
            }
        }
        let host = pageURL.host.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 } ?? url
        let card = Item.LinkCard(url: page.url ?? pageURL.absoluteString, site: page.siteName ?? host, title: page.title,
                                 summary: page.description, image: image)
        return Metadata(value: card, retry: retry)
    }

    /// The start of a successful response to `url` and the address it came
    /// from. Each hop, redirects included, must be https to a public name
    /// that resolves only to public addresses, and the request connects to
    /// the address that was checked rather than resolving the name again.
    private func get(_ url: URL, limit: Int, headers: [String: String], timeout: Duration? = nil) async -> Fetched? {
        guard case .fetched(let fetched) = await lookup(url, limit: limit, headers: headers, timeout: timeout) else { return nil }
        return fetched
    }

    /// What `get` came to, with a refusal told apart from no answer.
    private enum Lookup: Sendable {
        case fetched(Fetched)
        case refused
        /// Refused for now: the server said it was busy or failing, or its
        /// answer broke off. Not remembered, so the next post asks again.
        case busy
        case unanswered
    }

    private func lookup(_ url: URL, limit: Int, headers: [String: String], timeout: Duration? = nil) async -> Lookup {
        // A pinned request takes only a lower-case scheme.
        var target = url.withLowercaseScheme
        for _ in 0...Self.redirectLimit {
            let address: [UInt8]
            switch await publicAddress(of: target) {
            case .address(let found): address = found
            case .notPublic: return .refused
            case .unresolved: return .unanswered
            }
            guard !Task.isCancelled else { return .unanswered }
            var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: (timeout ?? self.timeout).seconds)
            // Pinned requests are written by hand, so nothing adds one for
            // us, and some hosts (Wikimedia) refuse requests without it.
            request.setValue(RSSConnector.userAgent, forHTTPHeaderField: "User-Agent")
            for (field, value) in headers {
                request.setValue(value, forHTTPHeaderField: field)
            }
            let data: Data, response: HTTPURLResponse
            do {
                (data, response) = try await client.send(request, upTo: limit, at: address)
            } catch ConnectorError.offline {
                return .unanswered
            } catch is CancellationError {
                return .unanswered
            } catch is HTTPResponseReader.Malformed {
                return .busy
            } catch {
                return .refused
            }
            switch response.statusCode {
            case 200..<300:
                return .fetched(Fetched(data: data, url: target, response: response))
            case 300..<400:
                guard let location = response.value(forHTTPHeaderField: "Location"),
                      let next = URL(string: location, relativeTo: target)?.absoluteURL else { return .refused }
                target = next.withLowercaseScheme
            case 408, 429, 500...599:
                return .busy
            default:
                return .refused
            }
        }
        return .refused
    }

    /// Where an address leads, as far as its name and what the name
    /// resolves to can say.
    enum Destination: Sendable, Hashable {
        /// https, at a public name whose every address is public.
        case publicInternet
        /// Not https, not a public name, or a name with an address that
        /// isn't public.
        case elsewhere
        /// A public name that gave no address in time.
        case unresolved
    }

    /// Where `url` leads, judged as a lookup's destination is. It is for
    /// a fetch that URLSession makes (`FeedDestinations`), which can't
    /// connect to the address checked as a lookup does: the name is
    /// resolved here only to be judged, and URLSession resolves it again
    /// to connect. Gives up as `.unresolved` after the lookup timeout.
    nonisolated func destination(of url: URL) async -> Destination {
        guard url.scheme?.lowercased() == "https", let host = url.host, PublicAddress.isPublicName(host) else { return .elsewhere }
        let addresses = addresses
        guard let resolved = await withDeadline(timeout, { await addresses.resolve(host) }), !resolved.isEmpty else { return .unresolved }
        return resolved.allSatisfy(PublicAddress.isPublic) ? .publicInternet : .elsewhere
    }

    /// The address to connect to for `url`, when it is https to a public
    /// name whose every address is public. IPv4 is preferred, as the one
    /// most likely to be reachable.
    private func publicAddress(of url: URL) async -> Resolved {
        guard url.scheme?.lowercased() == "https", let host = url.host, PublicAddress.isPublicName(host) else { return .notPublic }
        guard let resolved = await addresses.resolve(host), let first = resolved.first else { return .unresolved }
        guard resolved.allSatisfy(PublicAddress.isPublic) else { return .notPublic }
        return .address(resolved.first { $0.count == 4 } ?? first)
    }

    private enum Resolved {
        case address([UInt8])
        /// Not https, not a public name, or a name with an address that
        /// isn't public.
        case notPublic
        /// A public name that gave no address.
        case unresolved
    }

    /// Share the work even while it is in flight. A lookup that got no
    /// answer may be tried by the next post that needs it. Don't remove
    /// a newer lookup that replaced this one after the cache filled.
    private func cached<Value: Sendable>(_ url: String, in cache: Cache<Value>,
                                         read: @escaping @Sendable () async -> Metadata<Value>) async -> Metadata<Value> {
        if let task = cache.tasks[url] { return await task.value }
        if cache.tasks.count >= Self.cacheLimit { cache.tasks.removeAll(keepingCapacity: true) }
        let task = Task { await read() }
        cache.tasks[url] = task
        let result = await task.value
        if result.retry, cache.tasks[url] == task { cache.tasks[url] = nil }
        return result
    }
}

/// What a ranged fetch got back.
public struct RangedResponse: Sendable, Hashable {
    /// The bytes received, from the start of the range (206) or of the file (200).
    public var data: Data
    /// 206 when the server sent the range asked for, 200 when it sent the file.
    public var statusCode: Int
    public var contentType: String?
    /// The whole file's length, when the server says.
    public var totalLength: Int?

    public init(data: Data, statusCode: Int, contentType: String?, totalLength: Int?) {
        self.data = data
        self.statusCode = statusCode
        self.contentType = contentType
        self.totalLength = totalLength
    }

    /// From `Content-Range: bytes a-b/total` on a 206, or `Content-Length` on a 200.
    static func totalLength(status: Int, contentLength: String?, contentRange: String?) -> Int? {
        if status == 206 {
            guard let total = contentRange?.split(separator: "/").last.map({ $0.trimmingCharacters(in: .whitespaces) }) else { return nil }
            return Int(total).flatMap { $0 >= 0 ? $0 : nil }
        }
        return contentLength.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }.flatMap { $0 >= 0 ? $0 : nil }
    }
}

/// Media as a service describes it, before every entry has a size.
struct UnsizedMedia: Sendable, Hashable {
    var kind: Item.Media.Kind
    var url: String
    var previewURL: String?
    var width: Int?
    var height: Int?
    var altText: String?

    var sized: Item.Media? {
        guard let width, let height else { return nil }
        return Item.Media(kind: kind, url: url, previewURL: previewURL, width: width, height: height, altText: altText)
    }
}

/// The icon a page's head declares for its site, for a feed that names
/// none. A touch icon (`apple-touch-icon`, made for a home screen, so large
/// and opaque) is preferred: the largest declared, where one without
/// `sizes` counts as iOS's 180 points and a later one wins a tie, as a
/// browser takes the last. Without one, the largest plain `icon` that says
/// it is at least `smallest` pixels; favicons are too small for a row.
/// SVG, `data:` and plain-http icons are skipped, since the app can't
/// draw or load them.
enum SiteIcon {
    static let smallest = 64
    static let touchIconDefault = 180

    static func parse(_ html: String, at pageURL: URL) -> String? {
        let head = html.range(of: "</head", options: .caseInsensitive).map { html[..<$0.lowerBound] } ?? html[...]
        // Links resolve against the document's first <base href>, wherever
        // in the head it stands; against the page when that one is no
        // address, never against a later one's.
        let base = FeedDiscovery.tags(named: ["base"], in: head).lazy
            .compactMap { FeedDiscovery.attributes(of: $0.body)["href"] }.first
            .map { HTMLText.decodeEntities($0).trimmingCharacters(in: .whitespaces) }
            .flatMap { URL(string: $0, relativeTo: pageURL)?.absoluteURL } ?? pageURL
        var best: (touch: Int, size: Int, url: String)?
        for tag in FeedDiscovery.tags(named: ["link"], in: head) {
            let attributes = FeedDiscovery.attributes(of: tag.body)
            let rel = Set((attributes["rel"] ?? "").lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
            let touch = rel.contains("apple-touch-icon") || rel.contains("apple-touch-icon-precomposed")
            guard touch || rel.contains("icon"),
                  let href = attributes["href"].map(HTMLText.decodeEntities)?.trimmingCharacters(in: .whitespaces),
                  !href.isEmpty, !href.lowercased().hasPrefix("data:"),
                  attributes["type"]?.lowercased().contains("svg") != true,
                  let url = URL(string: href, relativeTo: base)?.absoluteURL,
                  // The app loads pictures over https only.
                  url.scheme?.lowercased() == "https", url.host != nil,
                  !url.path.lowercased().hasSuffix(".svg") else { continue }
            let declared = largestSize(attributes["sizes"])
            let size = declared ?? (touch ? touchIconDefault : 0)
            guard touch || size >= smallest else { continue }
            let rank = (touch ? 1 : 0, size)
            if let current = best, (current.touch, current.size) > rank { continue }
            best = (rank.0, rank.1, url.withLowercaseScheme.absoluteString)
        }
        return best?.url
    }

    /// The largest square side in a `sizes` attribute ("57x57 72x72"), or
    /// nil when it gives none ("any", or missing).
    static func largestSize(_ sizes: String?) -> Int? {
        sizes?.lowercased().split(whereSeparator: \.isWhitespace).compactMap { size -> Int? in
            let sides = size.split(separator: "x").compactMap { Int($0) }
            return sides.count == 2 ? min(sides[0], sides[1]) : nil
        }.max()
    }
}

/// The preview a page declares for itself in its head.
struct OpenGraph: Hashable {
    var title: String
    var siteName: String?
    /// The page's canonical address, when it names one.
    var url: String?
    var imageURL: String?
    var imageWidth: Int?
    var imageHeight: Int?
    var imageAlt: String?
    var description: String?

    /// Reads `og:` (and `twitter:`) meta tags, falling back to `<title>`.
    /// Nil when the page has no title at all.
    static func parse(_ html: String, at pageURL: URL) -> OpenGraph? {
        let head = html.range(of: "</head", options: .caseInsensitive).map { html[..<$0.lowerBound] } ?? html[...]
        var meta: [String: String] = [:]
        var tags: [(key: String, value: String)] = []
        for tag in FeedDiscovery.tags(named: ["meta"], in: head) {
            let attributes = FeedDiscovery.attributes(of: tag.body)
            guard let key = (attributes["property"] ?? attributes["name"])?.lowercased(),
                  let content = attributes["content"] else { continue }
            let value = HTMLText.plainText(content)
            tags.append((key, value))
            if meta[key] == nil, !value.isEmpty {
                meta[key] = value
            }
        }
        let fallbackTitle = documentTitle(in: head)
        guard let title = meta["og:title"] ?? meta["twitter:title"] ?? fallbackTitle else { return nil }

        func absolute(_ string: String?) -> String? {
            guard let string, let url = URL(string: string, relativeTo: pageURL)?.absoluteURL,
                  let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
            return url.withLowercaseScheme.absoluteString
        }
        // The app loads pictures over https only and can neither measure nor
        // draw an SVG, so neither may stand in the way of one it can show.
        func usable(_ picture: [String: String], _ addresses: [String]) -> String? {
            guard picture["og:image:type"]?.lowercased().contains("svg") != true else { return nil }
            return addresses.lazy.compactMap { absolute(picture[$0]) }.first {
                $0.hasPrefix("https:") && URL(string: $0)?.path.lowercased().hasSuffix(".svg") == false
            }
        }
        let ogAddresses = ["og:image:secure_url", "og:image", "og:image:url"]
        let twitterAddresses = ["twitter:image", "twitter:image:src"]
        let ogPictures = pictures(in: tags, named: "og:image", addresses: ogAddresses)
        let twitterPictures = pictures(in: tags, named: "twitter:image", addresses: twitterAddresses)
        let ogURL = ogPictures.lazy.compactMap { usable($0, ogAddresses) }.first
        let imageURL = ogURL ?? twitterPictures.lazy.compactMap { usable($0, twitterAddresses) }.first
        // What the page says of the picture chosen, wherever it names the same
        // address, over http too, and first where the picture is usable. Two
        // pictures at different addresses may show different things, so
        // neither gets the other's size or description.
        func said(by pictures: [[String: String]], _ addresses: [String]) -> [[String: String]] {
            guard let imageURL else { return [] }
            let same = pictures.filter { picture in
                addresses.contains { absolute(picture[$0])?.drop { $0 != ":" } == imageURL.drop { $0 != ":" } }
            }
            return same.filter { usable($0, addresses) == imageURL } + same.filter { usable($0, addresses) != imageURL }
        }
        let ogSaid = said(by: ogPictures, ogAddresses), twitterSaid = said(by: twitterPictures, twitterAddresses)
        let size = ogSaid.first { $0["og:image:width"] != nil && $0["og:image:height"] != nil }
        let ogAlt = ogSaid.lazy.compactMap { $0["og:image:alt"] }.first
        let twitterAlt = twitterSaid.lazy.compactMap { $0["twitter:image:alt"] }.first
        // When the page names one picture in all, a description under the
        // other name can only be of that one.
        let named = ogPictures.filter { picture in ogAddresses.contains { picture[$0] != nil } }.count
            + twitterPictures.filter { picture in twitterAddresses.contains { picture[$0] != nil } }.count
        let onlyAlt = named == 1 ? meta["og:image:alt"] ?? meta["twitter:image:alt"] : nil
        return OpenGraph(
            title: title,
            siteName: meta["og:site_name"],
            url: absolute(meta["og:url"]),
            imageURL: imageURL,
            // A page can state any size. Past the bound a feed's stated size
            // is held to, the stated size is ignored and the image is measured.
            imageWidth: FeedParser.statedSide(size?["og:image:width"]),
            imageHeight: FeedParser.statedSide(size?["og:image:height"]),
            imageAlt: (ogURL != nil ? ogAlt ?? twitterAlt : twitterAlt ?? ogAlt) ?? onlyAlt,
            description: meta["og:description"] ?? meta["twitter:description"] ?? meta["description"]
        )
    }

    /// The pictures a page names, in its order, each with its own tags. A
    /// page may name several under one key, and what it says of a picture
    /// (its size, its description) follows that picture's address. So an
    /// address given again starts the next picture, an empty one too.
    private static func pictures(in tags: [(key: String, value: String)], named name: String, addresses: [String]) -> [[String: String]] {
        var pictures: [[String: String]] = []
        for (key, value) in tags where key == name || key.hasPrefix(name + ":") {
            let isAddress = addresses.contains(key)
            guard isAddress || !value.isEmpty else { continue }
            if pictures.isEmpty || (isAddress && pictures[pictures.count - 1][key] != nil) { pictures.append([:]) }
            if pictures[pictures.count - 1][key] == nil { pictures[pictures.count - 1][key] = value }
        }
        return pictures
    }

    private static func documentTitle(in head: Substring) -> String? {
        guard let open = head.range(of: "<title", options: .caseInsensitive),
              let start = head[open.upperBound...].firstIndex(of: ">"),
              let close = head[start...].range(of: "</title", options: .caseInsensitive) else { return nil }
        let text = HTMLText.plainText(String(head[head.index(after: start)..<close.lowerBound]))
        return text.isEmpty ? nil : text
    }
}

extension URL {
    /// This address with its scheme in lower case, as a page or a redirect
    /// may write "HTTPS://", which means the same.
    var withLowercaseScheme: URL {
        guard let scheme, scheme != scheme.lowercased() else { return self }
        return URL(string: scheme.lowercased() + absoluteString.dropFirst(scheme.count)) ?? self
    }
}
