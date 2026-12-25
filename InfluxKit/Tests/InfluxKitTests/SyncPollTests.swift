import Testing
@testable import InfluxKit

@Suite struct SyncPolling {
    @Test(arguments: [
        // On screen, as it was before there was a slower one.
        (true, 0, false, SyncPoll.interval),
        (true, 3, false, SyncPoll.interval),
        (true, 0, true, SyncPoll.interval),
        (true, nil, false, SyncPoll.interval),
        // Off screen, what waits or failed is tried again as soon.
        (false, 1, false, SyncPoll.interval),
        (false, nil, false, SyncPoll.interval),
        (false, 0, true, SyncPoll.interval),
        (false, 0, false, SyncPoll.offScreenInterval),
    ] as [(Bool, Int?, Bool, Duration)])
    func itSlowsOnlyOffScreenWithNothingToDo(onScreen: Bool, waiting: Int?, failed: Bool, gap: Duration) {
        #expect(SyncPoll.gap(onScreen: onScreen, waiting: waiting, failed: failed) == gap)
    }

    /// An app that looks every `SyncPoll.interval` and counts its polls.
    private final class App {
        private var poll = SyncPoll()
        private var now = ContinuousClock.now
        private(set) var polls = 0

        func run(minutes: Int, waiting: Int? = 0, failed: Bool = false) {
            for _ in 0..<minutes * 12 {
                now += SyncPoll.interval
                if poll.isDue(at: now, waiting: waiting, failed: failed) { polls += 1 }
            }
        }

        func setOnScreen(_ onScreen: Bool) {
            if poll.setOnScreen(onScreen, at: now) { polls += 1 }
        }
    }

    @Test func aHiddenAppPollsTwiceInTenMinutes() {
        let app = App()
        app.run(minutes: 10)
        #expect(app.polls == 120)
        app.setOnScreen(false)
        app.run(minutes: 10)
        #expect(app.polls == 122)
    }

    @Test func aHiddenAppWithSomethingToSendKeepsTrying() {
        let app = App()
        app.setOnScreen(false)
        app.run(minutes: 1, waiting: 2)
        #expect(app.polls == 12)
        app.run(minutes: 1, failed: true)
        #expect(app.polls == 24)
        // Sent, and iCloud reached again.
        app.run(minutes: 4)
        #expect(app.polls == 24)
    }

    @Test func comingOnScreenPollsOnceAtOnce() {
        let app = App()
        // Seen from the start: nothing changed.
        app.setOnScreen(true)
        #expect(app.polls == 0)
        app.setOnScreen(false)
        app.setOnScreen(false)
        #expect(app.polls == 0)
        app.setOnScreen(true)
        app.setOnScreen(true)
        #expect(app.polls == 1)
        // And goes on at the fast pace.
        app.run(minutes: 1)
        #expect(app.polls == 13)
        // The last of those counts once it is hidden again.
        app.setOnScreen(false)
        app.run(minutes: 4)
        #expect(app.polls == 13)
        app.run(minutes: 1)
        #expect(app.polls == 14)
    }
}
