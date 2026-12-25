#if canImport(UIKit)
import Testing
import UIKit
@testable import Influx

/// A Bluesky refresh starts only with iOS's time to finish it.
@MainActor
@Suite struct BlueskyRefreshGrantTests {
    /// Stands in for iOS: what it gave, what came back, and its expiry handlers.
    @MainActor
    private final class System {
        var refuses = false
        private(set) var given = 0
        private(set) var ended: [Int] = []
        private(set) var expire: [@MainActor @Sendable () -> Void] = []

        func grants(unclaimed: Duration = .seconds(60)) -> BlueskyRefreshGrants {
            BlueskyRefreshGrants(unclaimed: unclaimed, begin: { expired in
                guard !self.refuses else { return .invalid }
                self.given += 1
                self.expire.append(expired)
                return UIBackgroundTaskIdentifier(rawValue: self.given)
            }, finish: { self.ended.append($0.rawValue) })
        }

        func wait(for count: Int) async throws {
            for _ in 0..<200 where ended.count < count { try await Task.sleep(for: .milliseconds(10)) }
        }
    }

    @Test func noRefreshIsAllowedWithoutTheTime() {
        let system = System()
        system.refuses = true
        #expect(!system.grants().take())
        #expect(system.ended.isEmpty)
    }

    @Test func aRefreshHoldsTheTimeTakenForItUntilItEnds() async throws {
        let system = System(), grants = system.grants()
        #expect(grants.take())
        let release = grants.claim()
        #expect(system.given == 1 && system.ended.isEmpty)
        release()
        try await system.wait(for: 1)
        #expect(system.ended == [1])
    }

    @Test func twoAccountsHoldTheirOwn() async throws {
        let system = System(), grants = system.grants()
        #expect(grants.take() && grants.take())
        let first = grants.claim(), second = grants.claim()
        #expect(system.given == 2)
        first()
        try await system.wait(for: 1)
        #expect(system.ended == [1])
        second()
        try await system.wait(for: 2)
        #expect(system.ended == [1, 2])
    }

    @Test func timeNoRefreshCameForIsGivenBack() async throws {
        let system = System(), grants = system.grants(unclaimed: .milliseconds(20))
        #expect(grants.take())
        try await system.wait(for: 1)
        #expect(system.ended == [1])
    }

    @Test func timeIOSEndedIsNeitherHandedOverNorEndedTwice() async throws {
        let system = System(), grants = system.grants()
        #expect(grants.take())
        system.expire[0]()
        #expect(system.ended == [1])
        let release = grants.claim()
        #expect(system.given == 2)
        release()
        try await system.wait(for: 2)
        #expect(system.ended == [1, 2])
    }
}
#endif
