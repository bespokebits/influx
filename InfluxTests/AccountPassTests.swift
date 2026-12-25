import Foundation
import InfluxKit
import Synchronization
import Testing
@testable import Influx

// Passes over the signed-in accounts, against two stand-in Mastodon servers.

/// Two instances, one of which can stop answering: a read sent to it then
/// waits until it is let go. Every timeline and bookmark list holds one post.
private final class TwoServers: HTTPClient {
    private struct State {
        var quiet = false
        var asked: [String] = []
    }

    private let state = Mutex(State())

    /// Whether quiet.example leaves reads waiting.
    var isQuiet: Bool {
        get { state.withLock { $0.quiet } }
        set { state.withLock { $0.quiet = newValue } }
    }

    /// Each read so far, as its host and path, in the order it came.
    var asked: [String] { state.withLock { $0.asked } }

    func sendRefusingRedirects(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, let host = url.host() else { throw ConnectorError.offline }
        var body = "{}"
        if request.httpMethod == "GET" {
            state.withLock { $0.asked.append(host + url.path()) }
            while host == "quiet.example", isQuiet {
                try await Task.sleep(for: .milliseconds(10))
            }
            // Nothing follows the one post, newer or older.
            body = url.query()?.contains("_id=") == true ? "[]" : "[\(Self.status(on: host, id: url.path().hasSuffix("bookmarks") ? "2" : "1"))]"
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]) else {
            throw ConnectorError.offline
        }
        return (Data(body.utf8), response)
    }

    private static func status(on host: String, id: String) -> String {
        """
        {"id": "\(id)", "uri": "https://\(host)/statuses/\(id)", "created_at": "\(Date().addingTimeInterval(-60).formatted(.iso8601))",
         "account": {"id": "9", "acct": "cleo", "username": "cleo", "display_name": "Cleo"},
         "content": "<p>Post \(id)</p>", "spoiler_text": "", "mentions": [], "media_attachments": []}
        """
    }

    // The account reads above are all that these tests send.
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw ConnectorError.offline }
    func send(_ request: URLRequest, upTo limit: Int, at address: [UInt8]) async throws -> (Data, HTTPURLResponse) { throw ConnectorError.offline }
    func send(_ request: URLRequest, followingRedirectsOnlyTo allowed: @escaping @Sendable (URL) -> Bool) async throws -> (Data, HTTPURLResponse) {
        throw ConnectorError.offline
    }
}

@MainActor
@Suite struct AccountPassTests {
    // The one that can stop answering sorts first, so it would be asked first.
    private let quiet = MastodonMapper.homeSource(accountID: "@ana@quiet.example", colorIndex: 0)
    private let prompt = MastodonMapper.homeSource(accountID: "@ben@prompt.example", colorIndex: 1)

    /// Two signed-in Mastodon accounts, on screen, with nothing fetched yet.
    private func twoAccounts(_ servers: TwoServers) async throws -> (InfluxStore, Accounts) {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [quiet, prompt])
        let credentials = InMemoryCredentialStore()
        for (id, host) in [("@ana@quiet.example", "quiet.example"), ("@ben@prompt.example", "prompt.example")] {
            let session: [String: Any] = [
                "instance": "https://\(host)", "accountID": id, "accessToken": "token", "scope": "read write",
                "app": ["clientId": "influx", "clientSecret": "secret"],
            ]
            try credentials.setData(JSONSerialization.data(withJSONObject: session), for: id)
        }
        let accounts = Accounts(store: store, isSample: false, credentials: credentials, http: servers)
        await accounts.load()
        #expect(accounts.accounts.map(\.id) == ["@ana@quiet.example", "@ben@prompt.example"])
        #expect(accounts.accounts.allSatisfy { $0.isSignedIn })
        accounts.setOnScreen(true)
        return (store, accounts)
    }

    /// Waits up to 20 s, for a busy machine, until `condition` holds.
    private func eventually(_ condition: () async throws -> Bool) async throws -> Bool {
        for _ in 0..<2_000 {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test func anAccountWhoseServerNeverAnswersHoldsNoOtherUp() async throws {
        let servers = TwoServers()
        servers.isQuiet = true
        let (store, accounts) = try await twoAccounts(servers)
        let pass = Task { await accounts.refresh() }
        // The other account's post and its bookmark arrive all the same.
        #expect(try await eventually { try await store.remoteIDs(sourceID: prompt.id) == ["1", "2"] })
        #expect(try await store.remoteIDs(sourceID: quiet.id).isEmpty)
        // The pass ends when every account has.
        #expect(accounts.isRefreshing)
        servers.isQuiet = false
        await pass.value
        #expect(!accounts.isRefreshing)
        #expect(try await store.remoteIDs(sourceID: quiet.id) == ["1", "2"])
        // Its timeline before its bookmarks.
        let asked = servers.asked.filter { $0.hasPrefix("quiet.example") }
        #expect(asked.first == "quiet.example/api/v1/timelines/home")
        #expect(asked.last == "quiet.example/api/v1/bookmarks")
    }

    @Test func signingOutDuringAPassEndsThatAccountsPartOnly() async throws {
        let servers = TwoServers()
        servers.isQuiet = true
        let (store, accounts) = try await twoAccounts(servers)
        let pass = Task { await accounts.refresh(onlyDue: true) }
        #expect(try await eventually { servers.asked.contains("quiet.example/api/v1/timelines/home") })
        let first = try #require(accounts.accounts.first)
        await accounts.signOut(first)
        #expect(accounts.accounts.map(\.id) == ["@ben@prompt.example"])
        servers.isQuiet = false
        await pass.value
        #expect(!accounts.isRefreshing)
        #expect(try await store.sources().map(\.id) == [prompt.id])
        #expect(try await store.remoteIDs(sourceID: quiet.id).isEmpty)
        #expect(try await store.remoteIDs(sourceID: prompt.id) == ["1", "2"])
    }

    @Test func aShortAbsenceStartsNoPassAndALongOneDoes() async throws {
        let (_, accounts) = try await twoAccounts(TwoServers())
        // The first is due at launch.
        #expect(accounts.passes.nextPassAt == .distantPast)
        await accounts.refresh()
        let next = accounts.passes.nextPassAt
        #expect(next > Date())
        let ended = try #require(accounts.passes.lastFullPass)
        accounts.setOnScreen(false, now: ended + 20)
        accounts.setOnScreen(true, now: ended + 40)
        #expect(accounts.passes.nextPassAt == next)
        accounts.setOnScreen(false, now: ended + 60)
        accounts.setOnScreen(true, now: ended + 3_600)
        #expect(accounts.passes.nextPassAt == .distantPast)
    }

    @Test func aPassCutShortByLeavingRunsAgainOnReturn() async throws {
        let servers = TwoServers()
        servers.isQuiet = true
        let (_, accounts) = try await twoAccounts(servers)
        let pass = Task { await accounts.refresh() }
        let hasAsked = try await eventually { servers.asked.contains("quiet.example/api/v1/timelines/home") }
        #expect(hasAsked)
        accounts.setOnScreen(false)
        servers.isQuiet = false
        await pass.value
        #expect(accounts.passes.lastFullPass == nil)
        #expect(accounts.passes.nextPassAt > Date())
        accounts.setOnScreen(true)
        #expect(accounts.passes.nextPassAt == .distantPast)
        await accounts.refresh(onlyDue: true)
        #expect(accounts.passes.lastFullPass != nil)
        #expect(accounts.passes.nextPassAt > Date())
    }

    @Test func openingBookmarksReadsOnlyTheListsAndSideBySide() async throws {
        let servers = TwoServers()
        servers.isQuiet = true
        let (store, accounts) = try await twoAccounts(servers)
        let read = Task { await accounts.refreshBookmarks() }
        #expect(try await eventually { try await store.remoteIDs(sourceID: prompt.id) == ["2"] })
        servers.isQuiet = false
        await read.value
        #expect(try await store.remoteIDs(sourceID: quiet.id) == ["2"])
        #expect(Set(servers.asked) == ["quiet.example/api/v1/bookmarks", "prompt.example/api/v1/bookmarks"])
        #expect(servers.asked.count == 2)
    }
}
