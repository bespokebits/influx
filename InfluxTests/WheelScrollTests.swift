#if os(macOS)
import AppKit
import Testing
@testable import Influx

// A notched mouse wheel moves the Mac timeline further per notch than
// AppKit's default, and a trackpad's precise scrolls move exactly as before.
// Serialized so the timed runs never overlap.
@MainActor @Suite(.serialized)
struct WheelScrollTests {
    @Test func inactiveWheelChecksSyncBeforeAppKitMovesTheDocument() throws {
        let scroll = TimelineScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 600))
        scroll.documentView = FlippedView(frame: NSRect(x: 0, y: 0, width: 400, height: 10_000))
        let gate = SyncingGate(defaults: nil)
        let prior = SyncingGate.app
        SyncingGate.app = gate
        defer { SyncingGate.app = prior }
        let watcher = SyncReturns(isActive: { false }) { away, waiting in
            gate.cameBack(after: away, waitingForNetwork: waiting)
        }
        scroll.willScroll = watcher.willScrollTimeline
        let top = scroll.contentView.bounds.minY
        scroll.scrollWheel(with: try wheel(lines: -3))
        #expect(gate.isShowing)
        #expect(scroll.contentView.bounds.minY == top)
        #expect(!scroll.handledReaderInputRecently)
        gate.syncFinished(.synced)
        scroll.scrollWheel(with: try wheel(lines: -3))
        #expect(scroll.handledReaderInputRecently)
    }

    @Test func aTrackpadGestureHeldBySyncNeedsANewGestureAfterTheCoverLifts() throws {
        let scroll = TimelineScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 600))
        let gate = SyncingGate(defaults: nil)
        let prior = SyncingGate.app
        SyncingGate.app = gate
        defer { SyncingGate.app = prior }
        gate.show()
        scroll.scrollWheel(with: try pixels(-20, phase: .began))
        gate.syncFinished(.synced)
        let continuation = try pixels(-20, phase: .changed)
        #expect(continuation.phase == .changed)
        scroll.scrollWheel(with: continuation)
        #expect(!scroll.handledReaderInputRecently)
        scroll.scrollWheel(with: try pixels(-20, phase: .began))
        #expect(scroll.handledReaderInputRecently)
    }

    @Test func aWheelNotchMovesFurtherThanAppKitsDefault() async throws {
        let plain = try await moved(by: wheel(lines: -3), in: NSScrollView())
        let timeline = try await moved(by: wheel(lines: -3), in: TimelineScrollView())
        print("INFLUX-PERF wheel: 3 lines move \(plain) pt by default, \(timeline) pt in the timeline")
        #expect(timeline >= 3 * TimelineScrollView.wheelLineScroll - 1)
        #expect(timeline >= plain * 2)
    }

    @Test func aTrackpadScrollMovesTheSameAsAppKitsDefault() async throws {
        let plain = try await moved(by: pixels(-120), in: NSScrollView())
        let timeline = try await moved(by: pixels(-120), in: TimelineScrollView())
        #expect(plain > 0)
        #expect(timeline == plain)
    }

    @Test func aDirectScrollCancelsAnInFlightAnimatedScroll() async throws {
        let controller = TimelineViewController(app: .sample(count: 200), viewID: "all",
                                                jumps: TimelineJumps(), items: TimelineItems())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 900),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.makeKeyAndOrderFront(nil)
        defer {
            controller.tearDown()
            window.close()
        }
        let scrollView = controller.scrollView
        try await wait("the sample timeline to load") {
            (scrollView.documentView?.frame.height ?? 0) > scrollView.contentSize.height * 5
        }
        let start: CGFloat = 1_000
        let animatedTarget: CGFloat = 1_400
        let directTarget: CGFloat = 3_000
        controller.setViewportTop(start, animated: false)
        #expect(abs(controller.viewportTop - start) < 1)

        // Start a real AppKit clip-view animation directly so the test still
        // exercises cancellation on headless runners whose windows report
        // occluded.
        let clip = scrollView.contentView
        let targetOrigin = NSPoint(x: 0, y: animatedTarget - scrollView.contentInsets.top)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.25
            clip.animator().setBoundsOrigin(targetOrigin)
        }, completionHandler: nil)
        try await Task.sleep(for: .milliseconds(40))
        #expect(abs(controller.viewportTop - animatedTarget) > 1)
        controller.setViewportTop(directTarget, animated: false)
        #expect(abs(controller.viewportTop - directTarget) < 1)

        // Wait past the 0.25 s animation duration: the cancelled animation must
        // not snap the viewport back to `animatedTarget`.
        try await Task.sleep(for: .milliseconds(400))
        #expect(abs(controller.viewportTop - directTarget) < 1)
    }

    @Test func anOffScreenWindowMovesImmediatelyWhenAskedToAnimate() async throws {
        let controller = TimelineViewController(app: .sample(count: 200), viewID: "all",
                                                jumps: TimelineJumps(), items: TimelineItems())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 900),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        defer {
            controller.tearDown()
            window.close()
        }
        let scrollView = controller.scrollView
        try await wait("the sample timeline to load") {
            (scrollView.documentView?.frame.height ?? 0) > scrollView.contentSize.height * 5
        }
        let target: CGFloat = 1_500
        controller.setViewportTop(target, animated: true)
        #expect(abs(controller.viewportTop - target) < 1)
    }

    /// Wheels through the sample timeline for a few seconds, a three-line
    /// notch at a time as a quick spin would, and prints the hitch counter.
    /// The Test configuration is a debug build, so its figure is a
    /// pessimistic bound on the real one.
    @Test func wheelScrollingTheSampleTimeline() async throws {
        let travelled = try await scrollSampleTimeline(label: "wheel scroll", every: .milliseconds(66)) { try wheel(lines: -3) }
        #expect(travelled.points >= CGFloat(travelled.events) * 3 * TimelineScrollView.wheelLineScroll * 0.9)
    }

    /// The same distance per second as the wheel run, as a trackpad sends
    /// it: a small precise step every frame or so, to tell hitches that come
    /// from the speed apart from ones the wheel's bigger steps add.
    @Test func trackpadScrollingTheSampleTimelineAtTheSameSpeed() async throws {
        let travelled = try await scrollSampleTimeline(label: "trackpad scroll", every: .milliseconds(8)) { try pixels(-15) }
        #expect(travelled.points > 0)
    }

    // MARK: -

    /// Sends `event` every `interval` for 8 s through the sample timeline
    /// and prints the hitch counter as a INFLUX-PERF line.
    private func scrollSampleTimeline(label: String, every interval: Duration,
                                      event: () throws -> NSEvent) async throws -> (events: Int, points: CGFloat) {
        UserDefaults.standard.register(defaults: ["InfluxShowScrollDiagnostics": true])
        defer { UserDefaults.standard.register(defaults: ["InfluxShowScrollDiagnostics": false]) }
        let controller = TimelineViewController(app: .sample(count: 2_000), viewID: "all",
                                                jumps: TimelineJumps(), items: TimelineItems())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 900),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.makeKeyAndOrderFront(nil)
        defer {
            controller.tearDown()
            window.close()
        }
        let scrollView = controller.scrollView
        try await wait("the sample timeline to load") {
            (scrollView.documentView?.frame.height ?? 0) > scrollView.contentSize.height * 50
        }
        controller.setViewportTop(0, animated: false)
        try await Task.sleep(for: .seconds(1))
        // Only the scrolling frames count.
        controller.resetDiagnostics()

        let start = scrollView.contentView.bounds.minY
        let clock = ContinuousClock()
        let end = clock.now + .seconds(8)
        var events = 0
        while clock.now < end {
            scrollView.scrollWheel(with: try event())
            events += 1
            try await Task.sleep(for: interval)
        }
        try await Task.sleep(for: .milliseconds(500))
        let travelled = scrollView.contentView.bounds.minY - start
        let report = controller.diagnosticsText ?? ""
        print("INFLUX-PERF \(label): \(events) events, \(Int(travelled)) pt · \(report.replacingOccurrences(of: "\n", with: " · "))")
        #expect(report.contains("hitch"))
        return (events, travelled)
    }

    private func wheel(lines: Int32) throws -> NSEvent {
        let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                         wheel1: lines, wheel2: 0, wheel3: 0))
        let wheel = try #require(NSEvent(cgEvent: event))
        #expect(!wheel.hasPreciseScrollingDeltas)
        return wheel
    }

    private func pixels(_ points: Int32, phase: CGScrollPhase? = nil) throws -> NSEvent {
        let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                         wheel1: points, wheel2: 0, wheel3: 0))
        if let phase { event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue)) }
        let scroll = try #require(NSEvent(cgEvent: event))
        #expect(scroll.hasPreciseScrollingDeltas)
        return scroll
    }

    /// How far one event scrolls a tall document, in points.
    private func moved(by event: NSEvent, in scrollView: NSScrollView) async throws -> CGFloat {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        scrollView.frame = window.contentView!.bounds
        scrollView.hasVerticalScroller = true
        scrollView.documentView = FlippedView(frame: NSRect(x: 0, y: 0, width: 400, height: 100_000))
        window.contentView!.addSubview(scrollView)
        window.orderFront(nil)
        let start = scrollView.contentView.bounds.minY
        scrollView.scrollWheel(with: event)
        // Wheel steps may animate; let them settle.
        try await Task.sleep(for: .milliseconds(400))
        return scrollView.contentView.bounds.minY - start
    }

    private func wait(_ what: String, until condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(100)) }
        try #require(condition(), "timed out waiting for \(what)")
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
#endif
