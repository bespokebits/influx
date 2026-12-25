// Whether the reader can see the app on iPhone and iPad, for how often
// sources are fetched (ADR 0036).
#if os(iOS)
import SwiftUI
import Testing
@testable import Influx

@Test func onlyTheBackgroundLeavesTheScreen() {
    #expect(ScenePhase.active.isOnScreen == true)
    #expect(ScenePhase.background.isOnScreen == false)
    // Control Centre pulled down over the app, or the app starting up.
    #expect(ScenePhase.inactive.isOnScreen == nil)
}
#endif
