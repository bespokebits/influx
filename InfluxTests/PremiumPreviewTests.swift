import Foundation
import Testing
import InfluxKit
@testable import Influx

/// Influx Preview's switch between the app with Influx Premium and without.
@MainActor @Suite struct PremiumPreviews {
    private let server = URL(string: "https://sync.example.com")

    @Test func onlyInfluxPreviewWithAServerHasTheSwitch() {
        #expect(PremiumPreview.isOffered(bundleID: "dev.bespokebits.influx.preview", server: server))
        #expect(!PremiumPreview.isOffered(bundleID: "dev.bespokebits.influx.preview", server: nil))
        for other in ["dev.bespokebits.influx", "dev.bespokebits.influx.dev", nil] {
            #expect(!PremiumPreview.isOffered(bundleID: other, server: server))
        }
    }

    private func device(_ store: InfluxStore, server: StubSyncServer) -> SyncService {
        let service = SyncService(server: SyncServiceStub.server, store: store, credentials: InMemoryCredentialStore(),
                                  placeKeys: SyncServiceStub.placeKeys(), http: server, apple: StubAppleSignIn(),
                                  transport: nil, bundleID: "dev.bespokebits.influx.preview")
        service.start()
        return service
    }

    @Test func remoteOffPausesPremiumWithoutSigningOutOrClearingTheList() async throws {
        let cloud = InMemorySyncServer()
        let phone = try InfluxStore.inMemory(previewsPremium: true)
        let mac = try InfluxStore.inMemory(previewsPremium: true)
        let phoneSync = SyncCoordinator(store: phone, server: cloud)
        let macSync = SyncCoordinator(store: mac, server: cloud)
        let server = StubSyncServer()
        let first = device(phone, server: server)
        let second = device(mac, server: server)
        try await SyncServiceTests.eventually { first.enabled && second.enabled }
        try await mac.save(sources: [SyncServiceTests.feed])
        await second.signIn()
        try await SyncServiceTests.eventually { second.isSignedIn == true }
        try await second.feeds.pushFeedsIfChanged()
        let kept = try #require(await second.sessions.session())
        #expect(server.feedList == [SyncServiceStub.feed])

        await first.setPreviewPremium(false)
        try await phoneSync.sync()
        try await macSync.sync()
        try await SyncServiceTests.eventually { !second.enabled && !first.enabled }
        #expect(await second.sessions.session() == kept)
        #expect(await second.client.eventsRequest() == nil)
        #expect(try await !second.feeds.isOn())
        #expect(!second.servesReader)
        #expect(server.feedList == [SyncServiceStub.feed])
        #expect(!server.requests.contains { $0.hasPrefix("DELETE") })

        let cold = device(mac, server: server)
        try await SyncServiceTests.eventually { cold.choiceLoaded }
        #expect(!cold.enabled)
        #expect(cold.isSignedIn == nil)
        await first.setPreviewPremium(true)
        try await phoneSync.sync()
        try await macSync.sync()
        try await SyncServiceTests.eventually { second.enabled && cold.enabled }
        #expect(try await second.feeds.isOn())
        #expect(await second.sessions.session() == kept)
    }

    @Test func refusalKeepsTheChoiceAndReturnsToDirectFeeds() async throws {
        let store = try InfluxStore.inMemory(previewsPremium: true)
        let service = device(store, server: StubSyncServer(subscription: .required))
        try await SyncServiceTests.eventually { service.enabled }
        await service.signIn()
        try await SyncServiceTests.eventually { service.refused }
        #expect(service.enabled)
        #expect(!service.servesReader)
        #expect(try await !service.feeds.isOn())
        #expect(PremiumRow.refused.contains("checks feeds directly"))
    }

    @Test func storeIgnoresThePreviewPreferenceWithoutAPurchase() async throws {
        let store = try InfluxStore.inMemory()
        try await store.setSetting("preview.premium", to: Data("on".utf8))
        let (service, server) = try await SyncSubscriptionTests.service(.required, influx: store)
        #expect(!service.previewsPremium)
        #expect(!service.servesReader)
        #expect(try await !service.feeds.isOn())
        await service.setPreviewPremium(false)
        #expect(try await store.setting("preview.premium") == Data("on".utf8))
        #expect(server.purchases.isEmpty)
        #expect(!server.requests.contains("PUT /v1/feeds"))
    }
}
