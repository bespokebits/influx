import Foundation
import Testing
import InfluxKit
@testable import Influx

/// Influx Sync in the app (ADR 0045): absent without a server, and against
/// the stand-in server, signing in, the switch, a served article arriving
/// through a refresh pass, signing out and deleting.
@MainActor
@Suite struct SyncServiceTests {
    /// The device's own fetcher in a test: records what it was asked for.
    final class Direct: Connector, @unchecked Sendable {
        private let lock = NSLock()
        private var _fetched: [String] = []
        var fetched: [String] { lock.withLock { _fetched } }

        func handles(_ source: Source) -> Bool { source.kind == .rss }

        func fetch(_ request: FetchRequest, from source: Source) async throws -> FetchedPage {
            lock.withLock { _fetched.append(source.id) }
            return FetchedPage(items: [], newer: Cursor(rawValue: "direct"), older: nil)
        }
    }

    static let feed = Source(id: "rss:" + SyncServiceStub.feed, kind: .rss, title: "Example", url: SyncServiceStub.feed, colorIndex: 0)

    struct Rig {
        let store: InfluxStore
        let server: StubSyncServer
        let service: SyncService
        let direct: Direct
        let feeds: Feeds
    }

    static func rig(apple: StubAppleSignIn = StubAppleSignIn()) async throws -> Rig {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [feed])
        let server = StubSyncServer()
        let service = SyncService(server: SyncServiceStub.server, store: store, credentials: InMemoryCredentialStore(),
                                  placeKeys: SyncServiceStub.placeKeys(), http: server, apple: apple, transport: nil)
        service.start()
        let direct = Direct()
        let feeds = Feeds(store: store, isSample: false, syncFeeds: service.feeds, direct: direct)
        try await eventually { service.isSignedIn == false }
        return Rig(store: store, server: server, service: service, direct: direct, feeds: feeds)
    }

    /// Polls `condition` until it holds, for at most two seconds.
    static func eventually(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<400 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out")
    }

    // MARK: Without a server

    @Test func aBuildWithoutAServerHasNoInfluxSync() {
        // The test host is the Test configuration, whose setting is empty.
        #expect(SyncService.configuredServer == nil)
        #expect(SyncService.server(from: nil) == nil)
        #expect(SyncService.server(from: "") == nil)
        #expect(SyncService.server(from: "  ") == nil)
        #expect(SyncService.server(from: "http://sync.example.com") == nil)
        #expect(SyncService.server(from: "https://Sync.Example.com/any") == URL(string: "https://sync.example.com"))
    }

    @Test func withoutInfluxSyncEveryPassFetchesItself() async throws {
        let direct = Direct()
        let feeds = Feeds(store: try InfluxStore.inMemory(), isSample: false, direct: direct)
        #expect(await feeds.passConnector() as? Direct === direct)
    }

    @Test func theSessionIsKeptOnThisDeviceUnderTheAppsOwnService() {
        let keychain = SyncService.keychain(bundleID: "dev.bespokebits.influx.preview")
        #expect(keychain.service == "dev.bespokebits.influx.preview.sync-service")
        // Never iCloud Keychain.
        #expect(keychain.synchronizes == false)
        #expect(SyncService.keychain(bundleID: nil).service == "dev.bespokebits.influx.sync-service")
    }

    @Test func invitationsOnlySyncInAConfiguredBuildAndStayInTheirApp() throws {
        #expect(SyncService.invitations() == nil)
        let service = try #require(SyncService.invitations(bundleID: "example.app", enabled: true))
        #expect(service.synchronizes)
        #expect(service.service == "example.app.sync-invitations")
        #expect(SyncService.invitations(bundleID: nil, enabled: true) == nil)
    }

    @Test func foregroundAndSyncedSwitchSignInTheSecondDevice() async throws {
        let shared = InMemoryCredentialStore()
        let http = StubSyncServer()
        func device(_ store: InfluxStore) -> SyncService {
            let service = SyncService(server: SyncServiceStub.server, store: store, credentials: InMemoryCredentialStore(),
                                      placeKeys: SyncServiceStub.placeKeys(), http: http, apple: StubAppleSignIn(),
                                      transport: nil, invitations: shared, authorized: { $0 == "fixture" })
            service.start()
            return service
        }
        let first = device(try InfluxStore.inMemory())
        first.setOnScreen(true)
        await first.signIn()
        await first.setOn(true)
        try await Self.eventually { try !shared.accounts().isEmpty }
        let store = try InfluxStore.inMemory()
        let second = device(store)
        try await store.setSyncServiceFeeds(on: true)
        try await Self.eventually { second.isOn && second.isSignedIn == false }
        second.setOnScreen(true)
        try await Self.eventually { second.isSignedIn == true }
        #expect(http.requests.filter { $0 == "POST /v1/session" }.count == 1)
        #expect(http.requests.filter { $0 == "POST /v1/session/keychain" }.count == 1)
        await second.signOut()
        try await Self.eventually { second.isSignedIn == false }
        #expect(first.isSignedIn == true)
        first.setOnScreen(false)
        second.setOnScreen(false)
    }

    @Test func thePlaceKeyIsTheReadersInBothAppsAndOnEveryDevice() throws {
        let keys = SyncService.placeKeys(synchronizes: true)
        let keychain = try #require(keys.store as? KeychainCredentialStore)
        #expect(keychain.service == "dev.bespokebits.influx.place-key")
        #expect(keychain.synchronizes)
        // A build without iCloud keeps it on the device.
        #expect((SyncService.placeKeys(synchronizes: false).store as? KeychainCredentialStore)?.synchronizes == false)
    }

    @Test func theSectionSaysThePlaceGoesSealed() {
        #expect(SyncServiceSection.progressPrivate.contains("encrypted"))
        #expect(SyncServiceSection.progressOn.contains("Bluesky, Mastodon, or RSS"))
        #expect(SyncServiceSection.deleteMessage.contains("places"))
        // The feeds switch says what the server sees, and that progress
        // syncs without it.
        #expect(FeedUpdatesToggle.on.contains("which feeds you follow"))
        #expect(FeedUpdatesToggle.off.contains("reading progress still syncs"))
    }

    @Test func theSectionOffersInfluxCloudAsAnImprovementOverICloud() {
        #expect(SyncServiceSection.title == "Influx Cloud")
        #expect(SyncServiceSection.lead == "Improve syncing and timeline accuracy by enabling Influx Cloud.")
        #expect(SyncServiceSection.progressOff.contains("iCloud keeps your place"))
        // The comparison names only what Influx Cloud adds, and that iCloud stays.
        #expect(CloudComparisonSheet.rows.map(\.topic) == ["Your place on other devices", "Posts you already passed",
                                                            "RSS feeds", "Your reading progress"])
        #expect(CloudComparisonSheet.footer.contains("alongside iCloud"))
        // Neutral until the server is known to remove Influx at Apple.
        #expect(!SyncServiceSection.deleteMessage.contains("Apple Account"))
        #expect(SyncServiceSection.deleteMessage.hasSuffix("You sign in with Apple once more to confirm that it’s you."))
    }

    // MARK: Against the stand-in

    @Test func signedInThePlaceGoesThroughInfluxSyncAndSignedOutItStops() async throws {
        let rig = try await Self.rig()
        await rig.service.signIn()
        try await Self.eventually { rig.service.isSignedIn == true }
        _ = try await rig.store.moveReadingPlace(viewID: ReadingPosition.allViewID, to: (Date(), "post:001"))
        try await Self.eventually { rig.server.placeCount == 1 }
        #expect(try await rig.store.isSyncServiceCarrierOn())

        await rig.service.signOut()
        try await Self.eventually { try await !rig.store.isSyncServiceCarrierOn() }
        // The place stays, for iCloud.
        #expect(try await rig.store.readingPlace(viewID: ReadingPosition.allViewID)?.mergeKey == "post:001")
    }

    /// At launch, before `start()` has read the session, the syncing
    /// screen's read still reaches the server with a kept session.
    @Test func theLaunchReadOfThePlacesNeedsNoStart() async throws {
        let store = try InfluxStore.inMemory()
        let server = StubSyncServer()
        let service = SyncService(server: SyncServiceStub.server, store: store, credentials: InMemoryCredentialStore(),
                                  placeKeys: SyncServiceStub.placeKeys(), http: server, apple: StubAppleSignIn(), transport: nil)
        await service.signIn()
        let launched = SyncService(server: SyncServiceStub.server, store: store, credentials: InMemoryCredentialStore(),
                                   placeKeys: SyncServiceStub.placeKeys(), http: server, apple: StubAppleSignIn(), transport: nil)
        try await launched.sessions.keep(SyncServiceSession(token: "stub-session-1", readerID: "reader-stub"))
        #expect(launched.isSignedIn == nil)
        await launched.syncPlaces(within: .seconds(5))
        #expect(server.requests.contains("GET /v1/places"))
    }

    @Test func aLapsedReadersPlacesStayHere() async throws {
        let store = try InfluxStore.inMemory()
        let server = StubSyncServer(subscription: .lapsed)
        let service = SyncService(server: SyncServiceStub.server, store: store, credentials: InMemoryCredentialStore(),
                                  placeKeys: SyncServiceStub.placeKeys(), http: server, apple: StubAppleSignIn(), transport: nil)
        service.start()
        await service.signIn()
        _ = try await store.moveReadingPlace(viewID: ReadingPosition.allViewID, to: (Date(), "post:001"))
        await service.syncPlaces(within: .seconds(2))
        // The server refused: nothing went, and the place stays for iCloud.
        #expect(server.placeCount == 0)
        #expect(server.requests.contains("GET /v1/places"))
        #expect(!server.requests.contains("PUT /v1/places"))
        #expect(try await store.readingPlace(viewID: ReadingPosition.allViewID)?.mergeKey == "post:001")
    }

    @Test func waitingForAPassEndsAtItsLimit() async {
        let began = ContinuousClock.now
        await SyncService.wait(for: Task { try? await Task.sleep(for: .seconds(30)) }, upTo: .milliseconds(50))
        #expect(ContinuousClock.now - began < .seconds(5))
        await SyncService.wait(for: Task {}, upTo: .seconds(30))
        #expect(ContinuousClock.now - began < .seconds(10))
    }

    @Test func signInSwitchOnAServedArticleArrivesSwitchOffSignOut() async throws {
        let rig = try await Self.rig()
        await rig.service.signIn()
        try await Self.eventually { rig.service.isSignedIn == true }
        #expect(rig.service.notice == nil)

        await rig.service.setOn(true)
        #expect(rig.service.isOn)
        #expect(try await rig.store.isSyncServiceFeedsOn())

        // A pass asks for its connector at its start, then fetches as any
        // pass does.
        let connector = await rig.feeds.passConnector()
        #expect(connector is SyncServiceConnector)
        _ = try await Refresher(store: rig.store).refreshAll([Self.feed], with: connector)
        #expect(rig.server.feedList == [SyncServiceStub.feed])
        #expect(try await rig.store.rows().contains { $0.body == "An article Influx Cloud served." })
        #expect(rig.direct.fetched.isEmpty)

        await rig.service.setOn(false)
        #expect(!rig.service.isOn)
        #expect(await rig.feeds.passConnector() as? Direct === rig.direct)

        await rig.service.setOn(true)
        await rig.service.signOut()
        try await Self.eventually { rig.service.isSignedIn == false }
        #expect(rig.server.requestsButPlaces.last == "DELETE /v1/session")
        // The switch is every device's, so it stays; this device fetches
        // for itself again.
        #expect(rig.service.isOn)
        #expect(await rig.feeds.passConnector() as? Direct === rig.direct)
    }

    @Test func removingTheLastFeedTakesItOffTheServer() async throws {
        let rig = try await Self.rig()
        await rig.service.signIn()
        await rig.service.setOn(true)
        // A pass sends the list with the feed on it.
        await rig.feeds.refresh()
        await rig.feeds.feedListSent()
        #expect(rig.server.feedList == [SyncServiceStub.feed])

        // No feed is left to fall due, so no pass would send the empty list.
        await rig.feeds.delete(Self.feed)
        await rig.feeds.feedListSent()
        #expect(rig.server.feedList.isEmpty)
        #expect(rig.server.requestsButPlaces.last == "PUT /v1/feeds")
    }

    @Test func aFailedSendIsTriedAgainLater() async throws {
        let rig = try await Self.rig()
        await rig.service.signIn()
        await rig.service.setOn(true)
        await rig.feeds.refresh()
        await rig.feeds.feedListSent()
        #expect(rig.server.feedList == [SyncServiceStub.feed])

        // Offline as the last feed goes: the empty list doesn't arrive.
        rig.server.offline = true
        await rig.feeds.delete(Self.feed)
        await rig.feeds.feedListSent()
        #expect(rig.server.feedList == [SyncServiceStub.feed])

        // Back online, the next launch or return to the screen sends it.
        rig.server.offline = false
        rig.feeds.sendFeedList()
        await rig.feeds.feedListSent()
        #expect(rig.server.feedList.isEmpty)

        // With nothing changed, nothing more is sent.
        let sent = rig.server.requestsButPlaces.count
        rig.feeds.sendFeedList()
        await rig.feeds.feedListSent()
        #expect(rig.server.requestsButPlaces.count == sent)
    }

    @Test func removingAFeedWhileSignedOutSendsNothing() async throws {
        let rig = try await Self.rig()
        await rig.feeds.refresh()
        await rig.feeds.delete(Self.feed)
        await rig.feeds.feedListSent()
        #expect(rig.server.requests.isEmpty)
    }

    @Test func theSwitchWontTurnOnWhileSignedOut() async throws {
        let rig = try await Self.rig()
        await rig.service.setOn(true)
        #expect(!rig.service.isOn)
        #expect(try await !rig.store.isSyncServiceFeedsOn())
        #expect(rig.service.notice == SyncService.signInFirst)
    }

    @Test func deletingSignsOutAndTurnsTheSwitchOff() async throws {
        let rig = try await Self.rig()
        await rig.service.signIn()
        await rig.service.setOn(true)
        await rig.service.delete()
        try await Self.eventually { rig.service.isSignedIn == false }
        #expect(rig.server.deleted == 1)
        #expect(rig.server.requestsButPlaces.last == "DELETE /v1/reader")
        #expect(try await !rig.store.isSyncServiceFeedsOn())
        try await Self.eventually { !rig.service.isOn }
        #expect(rig.service.notice == SyncService.deleted)
    }

    @Test func closingTheAppleSheetWhileDeletingDeletesNothing() async throws {
        let rig = try await Self.rig()
        await rig.service.signIn()
        let refusing = SyncService(server: SyncServiceStub.server, store: rig.store, credentials: InMemoryCredentialStore(),
                                   placeKeys: SyncServiceStub.placeKeys(), http: rig.server, apple: StubAppleSignIn(failure: .cancelled), transport: nil)
        // Signed in through the first; the second shares its server, not
        // its keychain, so sign it in by its sessions directly.
        try await refusing.sessions.keep(SyncServiceSession(token: "stub-session-1", readerID: "reader-stub"))
        await refusing.delete()
        #expect(rig.server.deleted == 0)
        #expect(refusing.notice == "Nothing was deleted.")
        #expect(!refusing.offersDeleteWithoutApple)
    }

    @Test func whenAppleFailsWhileDeletingTheReaderMayDeleteWithoutIt() async throws {
        let rig = try await Self.rig()
        await rig.service.signIn()
        let failing = SyncService(server: SyncServiceStub.server, store: rig.store, credentials: InMemoryCredentialStore(),
                                  placeKeys: SyncServiceStub.placeKeys(), http: rig.server, apple: StubAppleSignIn(failure: .failed), transport: nil)
        try await failing.sessions.keep(SyncServiceSession(token: "stub-session-1", readerID: "reader-stub"))
        await failing.delete()
        #expect(failing.offersDeleteWithoutApple)
        #expect(rig.server.deleted == 0)
        await failing.deleteWithoutApple()
        #expect(rig.server.deleted == 1)
        #expect(failing.notice == SyncService.deletedWithoutApple)
    }

    @Test func noNetworkSaysSo() async throws {
        let rig = try await Self.rig()
        rig.server.offline = true
        await rig.service.signIn()
        #expect(rig.service.notice == "Couldn’t reach Influx Cloud. Check your connection and try again.")
        #expect(rig.service.isSignedIn == false)
    }

    // MARK: What the screen says

    @Test func eachFailureSaysWhatHappened() {
        #expect(SyncService.signInMessage(for: .cancelled) == nil)
        #expect(SyncService.signInMessage(for: .appleFailed)?.contains("Sign in with Apple didn’t finish") == true)
        #expect(SyncService.signInMessage(for: .server(.retryLater(nil))) == "Influx Cloud can’t sign you in right now. Try again in a few minutes.")
        #expect(SyncService.signInMessage(for: .server(.retryLater(Date())))?.hasPrefix("Influx Cloud can’t sign you in right now. Try again after ") == true)
        #expect(SyncService.deleteMessage(for: .cancelled) == "Nothing was deleted.")
        #expect(SyncService.deleteMessage(for: .server(.refused(status: 401, code: "unauthorized")))?.contains("nothing was deleted") == true)
        #expect(SyncService.deleteMessage(for: .server(.offline))?.hasSuffix("Nothing was deleted.") == true)
    }
}
