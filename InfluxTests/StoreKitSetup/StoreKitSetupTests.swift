// Readies a simulator for StoreKitSubscriptionsTests. It is a test bundle of
// its own (InfluxStoreKitSetup-iOS), first in the Influx-iOS scheme, because
// each bundle gets its own launch of the app.
//
// On a simulator that has never had a StoreKit test configuration, a purchase
// in the launch that first saves one goes to Apple's sandbox and waits for a
// sign-in nobody can give. A later launch buys from the local configuration.
// So this launch saves it, and buys nothing.
import Foundation
import StoreKitTest
import Testing
@testable import Influx

private final class BundleToken {}

@Suite(.timeLimit(.minutes(2)))
struct StoreKitSetupTests {
    @Test func theTestConfigurationIsSavedForTheNextLaunch() async throws {
        let url = try #require(Bundle(for: BundleToken.self).url(forResource: "InfluxSyncTest", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: url)
        #expect(try await StoreKitSubscriptions().product(id: "com.example.influx.sync.monthly") != nil)
        _ = session
    }
}
