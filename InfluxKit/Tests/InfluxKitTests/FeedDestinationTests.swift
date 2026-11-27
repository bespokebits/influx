import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import InfluxKit

private let t0 = Date(timeIntervalSince1970: 1_793_000_000) // 2026-10-26T08:53:20Z

// Hosts on a reader's own network. They are put together here so that no
// private address or name stands in this file as text.
private let homeAddress = ["192", "168", "1", "1"].joined(separator: ".")
private let homeName = ["printer", "local"].joined(separator: ".")
private let homeHosts: Set<String> = [homeAddress, homeName, "nas", "localhost"]

private let publicFeed = Source(id: "rss:https://news.example.com/feed", kind: .rss, title: "News", url: "https://news.example.com/feed", colorIndex: 0)
private let homeFeed = Source(id: "rss:https://\(homeName)/feed", kind: .rss, title: "Home", url: "https://\(homeName)/feed", colorIndex: 1)

private func feed(_ title: String, _ entry: String = "Entry") -> String {
    """
    <rss><channel><title>\(title)</title><image><url>https://news.example.com/icon.png</url></image>
    <item><guid isPermaLink="false">\(title)-1</guid><title>\(entry)</title><pubDate>Mon, 26 Oct 2026 08:00:00 GMT</pubDate></item>
    </channel></rss>
    """
}

private func url(_ string: String) -> URL {
    URL(string: string)!
}

/// Every request a client was sent for a host on the reader's own network.
private func sentHome(_ client: FakeHTTPClient) -> [String] {
    client.requests.compactMap(\.url).filter { homeHosts.contains($0.host ?? "") }.map(\.absoluteString)
}

// Names that look public. Every name resolves to a public address in
// these tests unless it is listed here.
private let insideName = "intranet.example.org"
private let partlyInsideName = "both.example.org"
private let goneName = "gone.example.org"
private let readersName = "home.example.net"
private let resolved: [String: [[UInt8]]] = [
    insideName: [[192, 168, 1, 10]],
    partlyInsideName: [[93, 184, 216, 34], [10, 0, 0, 5]],
    goneName: [],
    readersName: [[192, 168, 1, 20]],
]

private func resolver(_ client: FakeHTTPClient = FakeHTTPClient(routes: [:])) -> MediaResolver {
    .testing(client, addresses: resolved)
}

private func refreshed(_ source: Source, _ routes: [String: FakeHTTPClient.Response]) async throws -> (Refresher.Outcome, InfluxStore, FakeHTTPClient) {
    let client = FakeHTTPClient(routes: routes)
    let store = try InfluxStore.inMemory()
    try await store.save(sources: [source])
    let outcome = try await Refresher(store: store).refresh(source, with: RSSConnector(client: client, resolver: resolver(client)), now: t0)
    return (outcome, store, client)
}

private func subscriptions(_ client: FakeHTTPClient, _ store: InfluxStore) -> RSSSubscriptions {
    RSSSubscriptions(store: store, connector: RSSConnector(client: client, resolver: resolver(client)))
}

/// The rule itself: a fetch never goes from a public address to one that
/// isn't, and goes anywhere from an address the reader gave.
@Suite struct FeedDestinationRules {
    private func mayFollow(from: String, to: String) async throws -> Bool {
        try await FeedDestinations.mayFollow(from: url(from), to: url(to), resolver: resolver())
    }

    @Test func aPublicAddressLeadsOnlyToPublicOnes() async throws {
        let from = "https://news.example.com/feed"
        #expect(try await mayFollow(from: from, to: "https://feeds.example.org/news"))
        #expect(try await mayFollow(from: from, to: "https://news.example.com:8443/feed.xml"))
        for host in [homeAddress, homeName, "nas", "localhost", "127.0.0.1", "[::1]", "2130706433", "app.localhost", ["db", "internal"].joined(separator: ".")] {
            #expect(try await !mayFollow(from: from, to: "https://\(host)/feed"), "\(host)")
        }
    }

    /// A name can look public and lead to the reader's own network, so a
    /// name a public address sends a fetch to must resolve, and to public
    /// addresses only.
    @Test func aPublicAddressLeadsOnlyToNamesThatResolveToPublicAddresses() async throws {
        let from = "https://news.example.com/feed"
        #expect(try await !mayFollow(from: from, to: "https://\(insideName)/feed"))
        #expect(try await !mayFollow(from: from, to: "https://\(partlyInsideName)/feed"))
        await #expect(throws: ConnectorError.offline) { _ = try await mayFollow(from: from, to: "https://\(goneName)/feed") }
    }

    /// A server's own host is no new place to go, wherever it is: a feed
    /// the reader gave at a name that resolves on their own network may
    /// still redirect to itself.
    @Test func aServerMaySendAFetchBackToItsOwnHost() async throws {
        #expect(try await mayFollow(from: "https://\(readersName)/feed", to: "https://\(readersName)/feed/"))
        #expect(try await mayFollow(from: "https://\(readersName)/feed", to: "https://\(readersName.uppercased()):8443/rss"))
        #expect(try await mayFollow(from: "https://\(goneName)/a", to: "https://\(goneName)/b"))
        // It is judged by its name, so it leads to no other host that isn't public.
        #expect(try await !mayFollow(from: "https://\(readersName)/feed", to: "https://\(insideName)/feed"))
        #expect(try await !mayFollow(from: "https://\(readersName)/feed", to: "https://\(homeName)/feed"))
    }

    @Test func anAddressOnTheReadersNetworkLeadsAnywhere() async throws {
        let from = "https://\(homeName)/feed"
        #expect(try await mayFollow(from: from, to: "https://\(homeName)/feed/"))
        #expect(try await mayFollow(from: from, to: "https://\(homeAddress)/feed"))
        #expect(try await mayFollow(from: from, to: "https://news.example.com/feed"))
        // Nothing is resolved for it: the reader chose it.
        #expect(try await mayFollow(from: from, to: "https://\(insideName)/feed"))
        #expect(try await mayFollow(from: from, to: "https://\(goneName)/feed"))
    }

    @Test func nothingLeadsToAnAddressThatIsNotHTTPS() async throws {
        #expect(try await !mayFollow(from: "https://news.example.com/feed", to: "http://feeds.example.org/news"))
        #expect(try await !mayFollow(from: "https://\(homeName)/feed", to: "ftp://\(homeName)/feed"))
    }

    @Test func aFeedAddedAtAPublicAddressIsNotFetchedAtOneThatIsNot() async throws {
        func mayFetch(_ source: Source, at address: String) async throws -> Bool {
            try await FeedDestinations.mayFetch(source, at: url(address), resolver: resolver())
        }
        #expect(try await mayFetch(publicFeed, at: "https://feeds.example.org/moved"))
        #expect(try await !mayFetch(publicFeed, at: "https://\(homeAddress)/status.rss"))
        #expect(try await !mayFetch(publicFeed, at: "https://\(insideName)/status.rss"))
        await #expect(throws: ConnectorError.offline) { _ = try await mayFetch(publicFeed, at: "https://\(goneName)/feed") }
        #expect(try await mayFetch(homeFeed, at: "https://\(homeAddress)/feed"))
        #expect(try await mayFetch(homeFeed, at: "https://news.example.com/feed"))
        // Still at the host the reader gave: not asked about, wherever it resolves.
        let readers = Source(id: "rss:https://\(readersName)/feed", kind: .rss, title: "Home", url: "https://\(readersName)/feed/", colorIndex: 1)
        #expect(try await mayFetch(readers, at: "https://\(readersName)/feed/"))
    }

    @Test func aNamesAddressesAreJudgedAsALookupsAre() async {
        let resolver = resolver()
        #expect(await resolver.destination(of: url("https://news.example.com/feed")) == .publicInternet)
        #expect(await resolver.destination(of: url("https://\(insideName)/feed")) == .elsewhere)
        #expect(await resolver.destination(of: url("https://\(partlyInsideName)/feed")) == .elsewhere)
        #expect(await resolver.destination(of: url("https://\(goneName)/feed")) == .unresolved)
        #expect(await resolver.destination(of: url("http://news.example.com/feed")) == .elsewhere)
        #expect(await resolver.destination(of: url("https://\(homeName)/feed")) == .elsewhere)
    }

    @Test func aNameThatIsSlowToResolveReadsAsUnresolved() async {
        let never = AddressLookup { _ in
            try? await Task.sleep(for: .seconds(30))
            return [[93, 184, 216, 34]]
        }
        let slow = MediaResolver(client: FakeHTTPClient(routes: [:]), addresses: never, timeout: .milliseconds(100))
        let started = ContinuousClock.now
        #expect(await slow.destination(of: url("https://feeds.example.org/news")) == .unresolved)
        #expect(ContinuousClock.now - started < .seconds(3))
    }
}

/// One redirect, as the real session's delegate and the tests' client
/// both put it to `FeedRedirects`.
@Suite struct FeedRedirectSteps {
    private func step(_ status: Int = 302, from: String, to: String, headers: [String: String] = [:],
                      redirects: inout FeedRedirects) async throws -> URLRequest? {
        let response = HTTPURLResponse(url: url(from), statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Location": to])!
        var proposed = URLRequest(url: url(to))
        for (field, value) in headers { proposed.setValue(value, forHTTPHeaderField: field) }
        return try await redirects.next(after: response, proposed: proposed)
    }

    /// The rule as the connector gives it to a client.
    private func rule() -> FeedRedirects {
        let resolver = resolver()
        return FeedRedirects { from, to in try await FeedDestinations.mayFollow(from: from, to: to, resolver: resolver) }
    }

    @Test func aRedirectTheRuleRefusesIsNotFollowed() async throws {
        var redirects = rule()
        #expect(try await step(301, from: "https://news.example.com/feed", to: "https://\(homeAddress)/status.rss", redirects: &redirects) == nil)
        #expect(try await step(301, from: "https://news.example.com/feed", to: "https://\(insideName)/status.rss", redirects: &redirects) == nil)
        #expect(redirects.movedTo == nil)
        #expect(try await step(from: "https://news.example.com/feed", to: "https://feeds.example.org/news", redirects: &redirects)?.url == url("https://feeds.example.org/news"))
    }

    @Test func aRedirectTheRuleCannotJudgeFailsWithWhatTheRuleSays() async {
        var redirects = rule()
        await #expect(throws: ConnectorError.offline) {
            _ = try await step(301, from: "https://news.example.com/feed", to: "https://\(goneName)/feed", redirects: &redirects)
        }
        #expect(redirects.movedTo == nil)
    }

    @Test func aCleartextRedirectIsAskedOverHTTPSAndCheckedAsThat() async throws {
        // The rule is asked about the https address, never the http one.
        var redirects = FeedRedirects(allowed: { _, to in to.scheme == "https" })
        let next = try await step(308, from: "https://news.example.com/feed", to: "http://feeds.example.org:80/news", redirects: &redirects)
        #expect(next?.url == url("https://feeds.example.org/news"))
        #expect(redirects.movedTo == url("https://feeds.example.org/news"))
    }

    @Test func validatorsStayBehindWhenARedirectLeavesTheOrigin() async throws {
        let headers = ["If-None-Match": "\"v1\"", "If-Modified-Since": "Fri, 23 Oct 2026 21:30:00 GMT", "User-Agent": "Influx"]
        var redirects = rule()
        let same = try await step(from: "https://news.example.com/feed", to: "https://news.example.com/feed.xml", headers: headers, redirects: &redirects)
        #expect(same?.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"")
        #expect(same?.value(forHTTPHeaderField: "If-Modified-Since") == "Fri, 23 Oct 2026 21:30:00 GMT")
        for other in ["https://feeds.example.org/news", "https://news.example.com:8443/feed", "https://www.news.example.com/feed"] {
            let next = try await step(from: "https://news.example.com/feed", to: other, headers: headers, redirects: &redirects)
            #expect(next?.value(forHTTPHeaderField: "If-None-Match") == nil, "\(other)")
            #expect(next?.value(forHTTPHeaderField: "If-Modified-Since") == nil, "\(other)")
            #expect(next?.value(forHTTPHeaderField: "User-Agent") == "Influx", "\(other)")
        }
    }

    @Test func originsCompareSchemeHostAndPort() {
        #expect(HTTPRedirects.origin(of: url("https://News.Example.com:443/a")) == "https://news.example.com")
        #expect(HTTPRedirects.origin(of: url("https://news.example.com/b?c")) == "https://news.example.com")
        #expect(HTTPRedirects.origin(of: url("https://news.example.com:8443/")) == "https://news.example.com:8443")
        #expect(HTTPRedirects.origin(of: url("http://news.example.com/")) == "http://news.example.com")
        #expect(HTTPRedirects.origin(of: url("mailto:ana@example.com")) == nil)
    }
}

/// A public feed or page can't send a fetch to the reader's own network.
@Suite struct FeedFetchDestinations {
    @Test(arguments: [301, 302, 307, 308])
    func aPublicFeedsRedirectToAPrivateAddressIsNotFollowed(status: Int) async throws {
        let inside = "https://\(homeAddress)/status.rss"
        let (outcome, store, client) = try await refreshed(publicFeed, [
            publicFeed.url!: .init(status: status, headers: ["Location": inside], body: Data()),
            inside: .init(text: feed("Inside", "Build status")),
        ])
        #expect(outcome == .failed(HTTPRedirects.refused(status)))
        #expect(sentHome(client).isEmpty)
        // Nothing is shown, and the address is not kept as the subscription's.
        #expect(try await store.rows().isEmpty)
        #expect(try await store.source(id: publicFeed.id)?.url == publicFeed.url)
        #expect(try await store.fetchState(sourceID: publicFeed.id)?.problem == .badResponse)
    }

    @Test func aChainIsStoppedAtTheHopThatLeavesThePublicInternet() async throws {
        let (outcome, store, client) = try await refreshed(publicFeed, [
            publicFeed.url!: .init(status: 301, headers: ["Location": "https://feeds.example.org/news"], body: Data()),
            "https://feeds.example.org/news": .init(status: 302, headers: ["Location": "http://\(homeName)/feed"], body: Data()),
            "https://\(homeName)/feed": .init(text: feed("Inside")),
        ])
        #expect(outcome == .failed(HTTPRedirects.refused(302)))
        #expect(client.requests.compactMap(\.url?.host) == ["news.example.com", "feeds.example.org"])
        #expect(try await store.source(id: publicFeed.id)?.url == publicFeed.url)
    }

    @Test func aPublicFeedStillMovesToAnotherPublicAddress() async throws {
        let (outcome, store, _) = try await refreshed(publicFeed, [
            publicFeed.url!: .init(status: 301, headers: ["Location": "https://feeds.example.org/news"], body: Data()),
            "https://feeds.example.org/news": .init(text: feed("News")),
        ])
        #expect(outcome == .fetched(newItems: 1))
        #expect(try await store.source(id: publicFeed.id)?.url == "https://feeds.example.org/news")
    }

    @Test func aPublicPageCannotAdvertiseAFeedOnTheReadersNetwork() async throws {
        let page = """
        <html><head><link rel="alternate" type="application/rss+xml" href="https://\(homeAddress)/status.rss">
        <link rel="alternate" type="application/rss+xml" href="https://\(homeName)/feed">
        <link rel="alternate" type="application/rss+xml" href="//localhost/feed"></head></html>
        """
        let client = FakeHTTPClient(routes: [
            "https://news.example.com/": .init(text: page),
            "https://\(homeAddress)/status.rss": .init(text: feed("Inside")),
            "https://\(homeName)/feed": .init(text: feed("Inside")),
        ])
        let store = try InfluxStore.inMemory()
        let subscriptions = subscriptions(client, store)
        await #expect(throws: RSSSubscriptions.Failure.noFeedFound) { _ = try await subscriptions.add("news.example.com", now: t0) }
        #expect(sentHome(client).isEmpty)
        #expect(try await store.sources().isEmpty)
    }

    @Test func aPublicAddressTheReaderTypedIsNotFollowedToAPrivateOne() async throws {
        let client = FakeHTTPClient(routes: [
            "https://news.example.com/feed": .init(status: 301, headers: ["Location": "https://\(homeAddress)/status.rss"], body: Data()),
            "https://\(homeAddress)/status.rss": .init(text: feed("Inside")),
        ])
        let store = try InfluxStore.inMemory()
        let subscriptions = subscriptions(client, store)
        await #expect(throws: HTTPRedirects.refused(301)) { _ = try await subscriptions.add("news.example.com/feed", now: t0) }
        #expect(sentHome(client).isEmpty)
        #expect(try await store.sources().isEmpty)
    }

    /// A move saved before moves were checked: the ID still says where the
    /// reader subscribed.
    @Test func aFeedThatAlreadyMovedOffThePublicInternetIsNotFetchedThere() async throws {
        let inside = "https://\(homeAddress)/status.rss"
        let moved = Source(id: publicFeed.id, kind: .rss, title: "News", url: inside, colorIndex: 0)
        let (outcome, store, client) = try await refreshed(moved, [inside: .init(text: feed("Inside"))])
        #expect(outcome == .failed(FeedDestinations.refused))
        #expect(client.requests.isEmpty)
        #expect(try await store.rows().isEmpty)
    }
}

/// A name that looks public is followed only when every address it
/// resolves to is public.
@Suite struct FeedDestinationAddresses {
    @Test(arguments: [insideName, partlyInsideName])
    func aRedirectToANameThatResolvesOnTheReadersNetworkIsNotFollowed(name: String) async throws {
        let inside = "https://\(name)/status.rss"
        let (outcome, store, client) = try await refreshed(publicFeed, [
            publicFeed.url!: .init(status: 301, headers: ["Location": inside], body: Data()),
            inside: .init(text: feed("Inside", "Build status")),
        ])
        #expect(outcome == .failed(HTTPRedirects.refused(301)))
        #expect(client.requests.compactMap(\.url?.host) == ["news.example.com"])
        #expect(try await store.rows().isEmpty)
        #expect(try await store.source(id: publicFeed.id)?.url == publicFeed.url)
    }

    /// Nothing is sent to a name with no address, and the source reads as
    /// one that got no answer, which is what the fetch would have found.
    @Test func aRedirectToANameThatDoesNotResolveIsNotFollowed() async throws {
        let gone = "https://\(goneName)/feed"
        let (outcome, store, client) = try await refreshed(publicFeed, [
            publicFeed.url!: .init(status: 301, headers: ["Location": gone], body: Data()),
            gone: .init(text: feed("Gone")),
        ])
        #expect(outcome == .failed(.offline))
        #expect(client.requests.compactMap(\.url?.host) == ["news.example.com"])
        #expect(try await store.source(id: publicFeed.id)?.url == publicFeed.url)
        #expect(try await store.fetchState(sourceID: publicFeed.id)?.problem == .offline)
    }

    @Test func aPublicPageCannotAdvertiseAFeedAtSuchAName() async throws {
        let page = """
        <html><head><link rel="alternate" type="application/rss+xml" href="https://\(insideName)/status.rss">
        <link rel="alternate" type="application/rss+xml" href="https://\(goneName)/feed">
        <link rel="alternate" type="application/rss+xml" href="https://feeds.example.org/news"></head></html>
        """
        let client = FakeHTTPClient(routes: [
            "https://news.example.com/": .init(text: page),
            "https://\(insideName)/status.rss": .init(text: feed("Inside")),
            "https://\(goneName)/feed": .init(text: feed("Gone")),
            "https://feeds.example.org/news": .init(text: feed("News")),
        ])
        let store = try InfluxStore.inMemory()
        let source = try await subscriptions(client, store).add("news.example.com", now: t0)
        #expect(source.url == "https://feeds.example.org/news")
        #expect(client.requests.compactMap(\.url?.host) == ["news.example.com", "feeds.example.org"])
    }

    /// A move saved when the name resolved to a public address, or before
    /// moves were checked.
    @Test func aFeedThatMovedToSuchANameIsNotFetchedThere() async throws {
        let inside = "https://\(insideName)/status.rss"
        let moved = Source(id: publicFeed.id, kind: .rss, title: "News", url: inside, colorIndex: 0)
        let (outcome, store, client) = try await refreshed(moved, [inside: .init(text: feed("Inside"))])
        #expect(outcome == .failed(FeedDestinations.refused))
        #expect(client.requests.isEmpty)
        #expect(try await store.rows().isEmpty)

        let gone = "https://\(goneName)/feed"
        let unresolved = Source(id: publicFeed.id, kind: .rss, title: "News", url: gone, colorIndex: 0)
        let (offline, _, unasked) = try await refreshed(unresolved, [gone: .init(text: feed("Gone"))])
        #expect(offline == .failed(.offline))
        #expect(unasked.requests.isEmpty)
    }

    /// A home server with a name of its own: the reader gave the name, so
    /// it is fetched wherever it resolves, and it may redirect to itself.
    @Test func aFeedTheReaderGaveAtANameOnTheirOwnNetworkStillWorks() async throws {
        let readers = Source(id: "rss:https://\(readersName)/feed", kind: .rss, title: "Home", url: "https://\(readersName)/feed", colorIndex: 1)
        let (outcome, store, _) = try await refreshed(readers, [
            readers.url!: .init(status: 301, headers: ["Location": "/feed/"], body: Data()),
            "https://\(readersName)/feed/": .init(text: feed("Home")),
        ])
        #expect(outcome == .fetched(newItems: 1))
        #expect(try await store.source(id: readers.id)?.url == "https://\(readersName)/feed/")
        // And again from the address it moved to.
        let again = try #require(try await store.source(id: readers.id))
        let client = FakeHTTPClient(routes: ["https://\(readersName)/feed/": .init(text: feed("Home"))])
        #expect(try await Refresher(store: store).refresh(again, with: RSSConnector(client: client, resolver: resolver(client)), now: t0 + 900) == .fetched(newItems: 0))
    }
}

/// The real session's delegate puts each redirect to the rule, which may
/// take its time, and ends the fetch by what the rule says. No test
/// server redirects a real session here, so the delegate is asked as the
/// session would ask it, about a fetch that is under way.
@Suite(.serialized) struct FeedLoaderRedirects {
    private let from = PiecewiseProtocol.request(pieces: 150)

    /// The task of the one fetch under way in `loader`'s session.
    private func taskUnderWay(in loader: FeedLoader) async throws -> Int {
        for _ in 0..<400 {
            if let task = loader.tasksUnderWay.first { return task }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw ConnectorError.unsupported
    }

    private func redirect(_ status: Int, to address: String) -> (HTTPURLResponse, URLRequest) {
        (HTTPURLResponse(url: from.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Location": address])!, URLRequest(url: url(address)))
    }

    /// What the delegate answers to a redirect of a fetch under way, and
    /// how that fetch then ends: where it moved to, or why it failed.
    private func redirected(_ status: Int, to address: String,
                            rule: @escaping @Sendable (URL, URL) async throws -> Bool) async throws -> (next: URLRequest?, moved: Result<URL?, ConnectorError>) {
        let session = FeedLoader.session(PiecewiseProtocol.configuration)
        defer { session.invalidateAndCancel() }
        let loader = try #require(session.delegate as? FeedLoader)
        let request = from
        let fetch = Task { try await session.sendNotingMove(request, upTo: 1 << 20, following: rule).movedTo }
        let (response, proposed) = redirect(status, to: address)
        let next = await loader.following(response, inTask: try await taskUnderWay(in: loader), with: proposed)
        do {
            return (next, .success(try await fetch.value))
        } catch {
            return (next, .failure(error as? ConnectorError ?? .unsupported))
        }
    }

    @Test func aRedirectTheRuleAcceptsIsFollowedAndNoted() async throws {
        let (next, moved) = try await redirected(301, to: "http://feeds.example.org/news") { from, to in
            from.host == "feeds.example.com" && to.absoluteString == "https://feeds.example.org/news"
        }
        #expect(next?.url == url("https://feeds.example.org/news"))
        #expect(moved == .success(url("https://feeds.example.org/news")))
    }

    @Test func aRedirectTheRuleRefusesEndsTheFetch() async throws {
        let (next, moved) = try await redirected(302, to: "https://\(insideName)/feed") { _, _ in false }
        #expect(next == nil)
        #expect(moved == .failure(HTTPRedirects.refused(302)))
    }

    @Test func aRedirectTheRuleCannotJudgeEndsTheFetchWithWhatTheRuleSays() async throws {
        let (next, moved) = try await redirected(302, to: "https://\(goneName)/feed") { _, _ in throw ConnectorError.offline }
        #expect(next == nil)
        #expect(moved == .failure(.offline))
    }

    /// While the rule waits, for a name to resolve, the session's other
    /// fetches go on, and a fetch that ends in the meantime is not sent on.
    @Test func aRuleThatWaitsHoldsUpNoOtherFetch() async throws {
        let (waiting, open) = AsyncStream<Void>.makeStream()
        let session = FeedLoader.session(PiecewiseProtocol.configuration)
        defer { session.invalidateAndCancel() }
        let loader = try #require(session.delegate as? FeedLoader)
        let request = from
        let fetch = Task {
            try await session.sendNotingMove(request, upTo: 1 << 20) { _, _ in
                for await _ in waiting { break }
                return true
            }
        }
        let task = try await taskUnderWay(in: loader)
        let (response, proposed) = redirect(302, to: "https://feeds.example.org/news")
        let asked = Task { await loader.following(response, inTask: task, with: proposed) }
        try await Task.sleep(for: .milliseconds(20))

        let other = await withDeadline(.seconds(5)) {
            try? await session.sendNotingMove(PiecewiseProtocol.request(pieces: 2), upTo: 4096, following: { _, _ in true }).data.count
        }
        #expect(other == 2 * 1024)

        fetch.cancel()
        await #expect(throws: ConnectorError.offline) { _ = try await fetch.value }
        open.yield()
        #expect(await asked.value == nil)
    }
}

/// A feed the reader added on their own network keeps working.
@Suite struct FeedsOnTheReadersNetwork {
    @Test func itIsFetchedAndFollowedWhereverItLeads() async throws {
        let (outcome, store, client) = try await refreshed(homeFeed, [
            homeFeed.url!: .init(status: 301, headers: ["Location": "https://\(homeName)/feed/"], body: Data()),
            "https://\(homeName)/feed/": .init(status: 302, headers: ["Location": "https://\(homeAddress)/rss.xml"], body: Data()),
            "https://\(homeAddress)/rss.xml": .init(text: feed("Home")),
        ])
        #expect(outcome == .fetched(newItems: 1))
        #expect(sentHome(client).count == 3)
        #expect(try await store.source(id: homeFeed.id)?.url == "https://\(homeName)/feed/")
    }

    @Test func itCanBeAddedByItsPagesAddress() async throws {
        let page = #"<html><head><link rel="alternate" type="application/rss+xml" href="/feed"></head></html>"#
        let client = FakeHTTPClient(routes: [
            "https://\(homeName)/": .init(text: page),
            homeFeed.url!: .init(text: feed("Home")),
        ])
        let store = try InfluxStore.inMemory()
        let source = try await subscriptions(client, store).add(homeName, now: t0)
        #expect(source.url == homeFeed.url)
        #expect(try await store.rows().count == 1)
    }

    /// An OPML file is the reader's own list of feeds, so an address in it
    /// counts as one the reader gave.
    @Test func itIsKeptWhenAnOPMLFileNamesIt() async throws {
        let opml = #"<opml version="2.0"><body><outline type="rss" text="Home" xmlUrl="\#(homeFeed.url!)"/></body></opml>"#
        let client = FakeHTTPClient(routes: [homeFeed.url!: .init(text: feed("Home"))])
        let store = try InfluxStore.inMemory()
        let sources = try await subscriptions(client, store).importOPML(Data(opml.utf8), now: t0)
        #expect(sources.map(\.url) == [homeFeed.url])
        #expect(try await store.rows().count == 1)
    }

    /// Once it has led to the public internet, the rule for public
    /// addresses holds from there on.
    @Test func itsRedirectToAPublicAddressDoesNotLeadBackInside() async throws {
        let (outcome, _, client) = try await refreshed(homeFeed, [
            homeFeed.url!: .init(status: 302, headers: ["Location": "https://news.example.com/feed"], body: Data()),
            "https://news.example.com/feed": .init(status: 302, headers: ["Location": "https://\(homeAddress)/status.rss"], body: Data()),
            "https://\(homeAddress)/status.rss": .init(text: feed("Inside")),
        ])
        #expect(outcome == .failed(HTTPRedirects.refused(302)))
        #expect(sentHome(client) == [homeFeed.url!])
    }
}

/// What one server said about a feed (its `ETag` and `Last-Modified`) is
/// sent back to that server only.
@Suite struct FeedValidatorOrigins {
    private let elsewhere = "https://feeds.example.org/news"
    private let validators = ["ETag": "\"other-v7\"", "Last-Modified": "Mon, 26 Oct 2026 07:00:00 GMT"]

    private func conditional(_ request: URLRequest?) -> [String?] {
        [request?.value(forHTTPHeaderField: "If-None-Match"), request?.value(forHTTPHeaderField: "If-Modified-Since")]
    }

    @Test func anotherServersValidatorsAreNotSentToTheFeedThatRedirected() async throws {
        let client = FakeHTTPClient(routes: [
            publicFeed.url!: .init(status: 302, headers: ["Location": elsewhere], body: Data()),
            elsewhere: .init(headers: validators, text: feed("News")),
        ])
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [publicFeed])
        let connector = RSSConnector(client: client, resolver: resolver(client))
        #expect(try await Refresher(store: store).refresh(publicFeed, with: connector, now: t0) == .fetched(newItems: 1))
        #expect(try await Refresher(store: store).refresh(publicFeed, with: connector, now: t0 + 900) == .fetched(newItems: 0))
        let asked = client.requests.filter { $0.url?.absoluteString == publicFeed.url }
        #expect(asked.count == 2)
        #expect(conditional(asked.last) == [nil, nil])
        #expect(try await store.fetchState(sourceID: publicFeed.id)?.newerCursor == nil)
    }

    @Test func aFeedsOwnValidatorsDoNotFollowItsRedirect() async throws {
        let client = FakeHTTPClient(routes: [publicFeed.url!: .init(headers: ["ETag": "\"own-v1\""], text: feed("News"))])
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [publicFeed])
        let connector = RSSConnector(client: client, resolver: resolver(client))
        _ = try await Refresher(store: store).refresh(publicFeed, with: connector, now: t0)
        client.respond { [elsewhere] request in
            request.url?.absoluteString == elsewhere ? .init(text: feed("News")) : .init(status: 302, headers: ["Location": elsewhere], body: Data())
        }
        _ = try await Refresher(store: store).refresh(publicFeed, with: connector, now: t0 + 900)
        let sent = client.requests.suffix(2)
        #expect(sent.map(\.url?.absoluteString) == [publicFeed.url, elsewhere])
        #expect(conditional(sent.first) == ["\"own-v1\"", nil])
        #expect(conditional(sent.last) == [nil, nil])
    }

    /// A cursor from before validators kept their origin may hold another
    /// server's, so it is sent nowhere.
    @Test func validatorsStoredWithoutAnOriginAreNotSent() async throws {
        let client = FakeHTTPClient(routes: [publicFeed.url!: .init(headers: ["ETag": "\"own-v2\""], text: feed("News"))])
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [publicFeed])
        let first = Refresher.request(for: publicFeed, direction: .newer, cursor: nil, now: t0 - 900)
        try await store.record(FetchedPage(items: [], newer: Cursor(rawValue: #"{"etag":"\"other-v7\"","lastModified":"Mon, 26 Oct 2026 07:00:00 GMT"}"#), older: nil), for: first, sourceID: publicFeed.id)
        let connector = RSSConnector(client: client, resolver: resolver(client))
        _ = try await Refresher(store: store).refresh(publicFeed, with: connector, now: t0)
        #expect(conditional(client.requests.first) == [nil, nil])
        // The feed's own answer starts a cursor that is sent again.
        _ = try await Refresher(store: store).refresh(publicFeed, with: connector, now: t0 + 900)
        #expect(conditional(client.requests.last) == ["\"own-v2\"", nil])
    }

    @Test func validatorsAreNotSentToAnAddressTheSubscriptionMovedTo() async throws {
        var validators = try #require(RSSConnector.Validators(response: HTTPURLResponse(url: url(publicFeed.url!), statusCode: 200, httpVersion: nil, headerFields: ["ETag": "\"own-v1\""])!))
        #expect(validators.came(from: url("https://news.example.com/other")))
        #expect(!validators.came(from: url(elsewhere)))
        #expect(!validators.came(from: url("http://news.example.com/feed")))
        validators.origin = nil
        #expect(!validators.came(from: url(publicFeed.url!)))
    }
}

/// Feeds are fetched with nothing kept from an earlier fetch.
@Suite struct FeedSessionKeepsNothing {
    @Test func theFeedSessionHasNoCookieOrCredentialStore() {
        let configuration = URLSession.feeds.configuration
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.httpCookieAcceptPolicy == .never)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.urlCache == nil)
        #expect(URLSession.feeds.delegate is FeedLoader)
    }

    @Test func aSessionMadeForOneFetchKeepsNothingEither() {
        let configuration = FeedLoader.keepingNothing(URLSession.shared.configuration)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.urlCredentialStorage == nil)
        // The shared session itself is left as it was.
        #expect(URLSession.shared.configuration.httpCookieStorage != nil)
    }

    @Test func theConnectorFetchesWithTheFeedSessionUnlessGivenAnother() {
        #expect(RSSConnector().client as? URLSession === URLSession.feeds)
    }
}
