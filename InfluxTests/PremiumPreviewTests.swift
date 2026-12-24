import Foundation
import Testing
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

    @Test func premiumIsOnUntilItIsSwitchedOff() throws {
        let name = "PremiumPreviewTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(!PremiumPreview.isOff(bundleID: "dev.bespokebits.influx.preview", defaults: defaults))
        defaults.set(true, forKey: PremiumPreview.offKey)
        #expect(PremiumPreview.isOff(bundleID: "dev.bespokebits.influx.preview", defaults: defaults))
        // A stray value never turns Premium off in Influx itself.
        #expect(!PremiumPreview.isOff(bundleID: "dev.bespokebits.influx", defaults: defaults))
        #expect(!PremiumPreview.isOff(bundleID: nil, defaults: defaults))
    }
}
