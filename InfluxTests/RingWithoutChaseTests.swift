import Foundation
import Testing
@testable import Influx

/// The sync mark's arcs belong to a chase, so none show when there wasn't one.
@Suite struct RingWithoutChaseTests {
    @Test(arguments: [false, true])
    func aRecoveryShowsNoArcs(reduceMotion: Bool) {
        for phase in [RingMark.Phase.synced, .failed] {
            for t in [0, 0.05, 0.1, 0.19] {
                #expect(RingMark.frame(phase, elapsed: t, reduceMotion: reduceMotion).arcOpacities == [0, 0, 0])
                #expect(RingMark.frame(phase, elapsed: t, fromAngle: 0, reduceMotion: reduceMotion).arcOpacities.allSatisfy { $0 > 0 })
            }
        }
    }

    /// A background check that fails, and the next that works, never chase.
    @MainActor
    @Test func theClockForgetsAnEarlierChase() {
        let clock = RingMarkView.Clock()
        func move(_ phase: RingMark.Phase) -> Double? { clock.moved(to: phase, entering: false, reduceMotion: false).fromAngle }
        #expect(move(.syncing) == nil)
        #expect(move(.synced) != nil)
        #expect(move(.failed) == nil)
        #expect(move(.synced) == nil)
    }
}
