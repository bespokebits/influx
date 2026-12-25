import CoreGraphics
import Testing
@testable import Influx

@Suite struct RingMarkTests {
    private let one = CGSize(width: 1, height: 1)

    @Test func aPullFillsTheRingInSecondaryInkUntilItIsFarEnough() {
        #expect(RingMark.pullFrame(0).trackOpacity == 0)
        for pull in stride(from: CGFloat(0.1), through: 0.9, by: 0.1) {
            let frame = RingMark.pullFrame(pull)
            #expect(frame.trackOpacity == 1 && frame.trackDrawn == 1)
            #expect(frame.ringDrawn == pull)
            #expect(frame.tint == .ink2)
            #expect(frame.ringScale == one)
        }
        #expect(RingMark.pullFrame(1.4).ringDrawn == 1)
        #expect(RingMark.pullFrame(1, armedFor: 0).tint == .ink)
    }

    @Test func anArmedPullReturnsToRest() {
        #expect(RingMark.pullFrame(1, armedFor: RingMark.armLength).ringScale == one)
        #expect(RingMark.pullFrame(1, armedFor: 0.1, reduceMotion: true).ringScale == one)
    }

    @Test func syncedRestsOnATick() {
        let done = RingMark.frame(.synced, elapsed: RingMark.settleTime(.synced)!)
        #expect(done.tint == .ink)
        #expect(done.ringDrawn == 1 && done.ringOpacity == 1 && done.ringScale == one)
        #expect(done.tickDrawn == 1 && done.tickOpacity == 1)
        #expect(done.arcOpacities == [0, 0, 0])
        #expect(done.impressionOpacity == 0)
        #expect(done.exclamationOpacity == 0)
    }

    @Test func failedShowsARedRingAndAnExclamationMark() {
        let done = RingMark.frame(.failed, elapsed: RingMark.settleTime(.failed)!)
        #expect(done.tint == .alarm)
        #expect(done.ringDrawn == 1 && done.ringScale == one)
        #expect(done.exclamationScale == 1 && done.exclamationOpacity == 1)
        #expect(done.tickOpacity == 0)
        #expect(done.arcOpacities == [0, 0, 0])
    }

    @Test func reduceMotionNeverTurnsStampsOrSquashes() {
        for phase in [RingMark.Phase.starting, .syncing, .synced, .failed] {
            for t in stride(from: 0.0, to: 3, by: 0.05) {
                let frame = RingMark.frame(phase, elapsed: t, reduceMotion: true)
                #expect(frame.chaseAngle == 0)
                #expect(frame.ringScale == one)
                #expect(frame.impressionOpacity == 0)
                #expect(frame.exclamationScale == 0 || frame.exclamationScale == 1)
            }
        }
        // The arcs stay put and light up one after another.
        let lit = (0..<36).map { RingMark.frame(.syncing, elapsed: Double($0) / 20, reduceMotion: true).arcOpacities }
        for i in 0..<3 {
            #expect(lit.map { $0[i] }.max()! > 0.95)
            #expect(lit.map { $0[i] }.min()! >= 0.25 - 0.0001)
        }
        let done = RingMark.frame(.synced, elapsed: RingMark.settleTime(.synced, reduceMotion: true)!, reduceMotion: true)
        #expect(done.tickOpacity == 1 && done.ringDrawn == 1)
    }
}
