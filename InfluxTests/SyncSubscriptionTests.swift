import Foundation
import Testing
import InfluxKit
@testable import Influx

/// Influx Sync's subscription in the app (ADR 0051), against the stand-in
/// server and App Store: absent without a product, subscribing turns the
/// feeds on, lapse and restore, and the button's framework loading off the
/// main thread.
@MainActor
@Suite struct SyncSubscriptionTests {
    static func service(_ subscription: SyncServiceStub.Subscription, store: StubAppStore = StubAppStore(purchase: nil, restorable: false),
                        terms: URL? = URL(string: "https://example.com/terms"),
                        influx: InfluxStore? = nil) async throws -> (SyncService, StubSyncServer) {
        let server = StubSyncServer(subscription: subscription)
        let selling = SyncService.Selling(productID: StubAppStore.productID, store: store, terms: terms,
                                          privacy: URL(string: "https://example.com/privacy"), manage: { _ in })
        let service = SyncService(server: SyncServiceStub.server, store: try influx ?? InfluxStore.inMemory(), credentials: InMemoryCredentialStore(),
                                  placeKeys: SyncServiceStub.placeKeys(), http: server, apple: StubAppleSignIn(), transport: nil, selling: selling)
        service.start()
        try await SyncServiceTests.eventually { service.isSignedIn == false }
        await service.signIn()
        try await SyncServiceTests.eventually { service.isSignedIn == true }
        await service.readSubscription()
        return (service, server)
    }

    @Test func aBuildWithoutAProductSellsNothing() async throws {
        // The test host is the Test configuration, whose settings are empty.
        #expect(SyncService.configuredProduct == nil)
        #expect(SyncService.configuredTerms == nil && SyncService.configuredPrivacy == nil)
        #expect(SyncService.product(from: "  ") == nil)
        #expect(SyncService.product(from: " com.example.sync ") == "com.example.sync")
        #expect(SyncService.page(from: "http://example.com/terms") == nil)
        #expect(SyncService.page(from: "https://example.com/terms") == URL(string: "https://example.com/terms"))
        // A service without a product has no subscription and no panel.
        let rig = try await SyncServiceTests.rig()
        await rig.service.signIn()
        try await SyncServiceTests.eventually { rig.service.isSignedIn == true }
        #expect(rig.service.purchases == nil)
        #expect(rig.service.subscriptionPanel == nil)
        #expect(!rig.server.requests.contains { $0.hasSuffix(SyncServiceContract.Path.subscription) })
    }

    /// The price shows before signing in; what carries the place changes
    /// only once the server serves the reader.
    @Test func thePriceShowsBeforeSigningInAndTheCarrierFollowsTheSubscription() async throws {
        let (service, _) = try await Self.service(.required)
        #expect(!service.servesReader)
        #expect(service.priceBeforeSigningIn == nil)
        await service.subscribe()
        try await SyncServiceTests.eventually { service.servesReader }
        await service.signOut()
        await service.readSubscription()
        try await SyncServiceTests.eventually { service.priceBeforeSigningIn == "$3 a month" }
        #expect(!service.servesReader)
    }

    @Test func subscribingTurnsTheFeedsOnAndReadsThem() async throws {
        let (service, server) = try await Self.service(.required)
        final class Count { var value = 0 }
        let servedAgain = Count()
        service.servedAgain = { servedAgain.value += 1 }
        #expect(service.subscriptionPanel?.actions == [.startTrial, .restore])
        #expect(service.subscriptionPanel?.offer?.terms == "First month free, then $3 a month. Renews monthly until you cancel.")
        await service.subscribe()
        #expect(server.purchases.count == 1)
        #expect(service.isOn)
        try await SyncServiceTests.eventually { service.subscriptionPanel?.actions == [.manage] }
        try await SyncServiceTests.eventually { servedAgain.value == 1 }
        #expect(service.subscriptionPanel?.lines.first?.hasPrefix("Free until ") == true)
        #expect(service.subscriptionPanel?.lines.first?.hasSuffix(" Then $3 a month.") == true)
    }

    @Test func aSubscriptionsDateNamesTheYearOnlyWhenItIsFarOff() {
        let now = Date(timeIntervalSince1970: 1_798_050_000)
        #expect(!SyncService.day(now.addingTimeInterval(30 * 86_400), from: now).contains("20"))
        #expect(SyncService.day(now.addingTimeInterval(-300 * 86_400), from: now).contains("2026"))
    }

    /// A place saved while the server refused the reader goes up once the
    /// subscription serves them, with the app still on screen.
    @Test func subscribingSendsThePlacesWaitingHere() async throws {
        let influx = try InfluxStore.inMemory()
        let (service, server) = try await Self.service(.required, influx: influx)
        _ = try await influx.moveReadingPlace(viewID: ReadingPosition.allViewID, to: (Date(), "post:001"))
        await service.syncPlaces(within: .seconds(2))
        #expect(server.placeCount == 0)
        await service.subscribe()
        try await SyncServiceTests.eventually { server.placeCount == 1 }
    }

    @Test func anApprovedPurchaseTurnsTheFeedsOnThenReadsThem() async throws {
        let store = StubAppStore(purchase: "pending", restorable: false)
        let (service, server) = try await Self.service(.required, store: store)
        final class Reads { var feedsOn: [Bool] = [] }
        let reads = Reads()
        service.servedAgain = { reads.feedsOn.append(service.isOn) }
        await service.subscribe()
        #expect(server.purchases.isEmpty)
        // The section's state arrives through the purchases' change stream.
        try await SyncServiceTests.eventually { service.subscription.waitingForApproval }
        #expect(!service.isOn)
        // Approved later: StoreKit reports it, the server takes it, and the
        // switch goes on before the feeds are read again.
        store.approve()
        try await SyncServiceTests.eventually { reads.feedsOn == [true] }
        #expect(server.purchases.count == 1)
        #expect(service.isOn)
    }

    @Test func withoutBothPagesThereIsNoSubscribe() async throws {
        let (service, _) = try await Self.service(.required, terms: nil)
        #expect(!service.hasSubscriptionLinks)
        #expect(service.subscriptionPanel?.actions == [.restore])
    }

    @Test func aLapsedReaderRestores() async throws {
        let (service, server) = try await Self.service(.lapsed, store: StubAppStore(purchase: nil, restorable: true, trialUsed: true))
        #expect(service.subscriptionPanel?.actions == [.subscribeAgain, .restore])
        #expect(service.subscriptionPanel?.lines.first?.hasPrefix("Your subscription ended ") == true)
        await service.restorePurchases()
        #expect(server.purchases.count == 1)
        try await SyncServiceTests.eventually { service.subscriptionPanel?.actions == [.manage] }
        // Restoring doesn't turn the switch on: only Subscribe does.
        #expect(!service.isOn)
    }

    @Test func aServerThatServesEveryReaderShowsNothing() async throws {
        let (service, _) = try await Self.service(.notRequired)
        try await SyncServiceTests.eventually { service.subscription.subscription != nil }
        #expect(service.subscriptionPanel == nil)
    }

    /// The system's Sign in with Apple button comes from InfluxWebSignIn,
    /// loaded off the main thread. This records how long the load takes,
    /// for the record in ADR 0051, and that the button is made.
    @Test func theButtonsFrameworkLoadsOffTheMainThread() async throws {
        let wasLoaded = dlopen("/System/Library/Frameworks/AuthenticationServices.framework/AuthenticationServices", RTLD_NOLOAD) != nil
        let clock = ContinuousClock()
        let started = clock.now
        let make = try #require(await AppleButtonFramework.load())
        let took = clock.now - started
        FileHandle.standardError.write(Data("INFLUX-TIMING loading InfluxWebSignIn took \(took); AuthenticationServices loaded before: \(wasLoaded)\n".utf8))
        let button = make(false, 18) {}
        #expect(String(describing: type(of: button)).contains("ASAuthorizationAppleIDButton"))
    }
}
