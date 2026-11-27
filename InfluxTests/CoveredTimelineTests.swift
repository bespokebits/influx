#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import Influx

/// While Find covers the phone's timeline, its rows are hidden from
/// VoiceOver, and they come back when Find closes (#309). A UI test can't
/// see this: its view of the screen keeps rows that VoiceOver can't reach.
@MainActor
@Test func aCoveredTimelineHidesItsRowsFromVoiceOver() {
    let app = AppModel.sample(count: 20)
    let jumps = TimelineJumps()
    let items = TimelineItems()
    let controller = TimelineViewController(app: app, viewID: "all", jumps: jumps, items: items)
    defer { controller.tearDown() }
    #expect(!controller.view.accessibilityElementsHidden)

    TimelineScreen(app: app, viewID: "all", jumps: jumps, items: items, isCovered: true).apply(to: controller)
    #expect(controller.view.accessibilityElementsHidden)

    TimelineScreen(app: app, viewID: "all", jumps: jumps, items: items).apply(to: controller)
    #expect(!controller.view.accessibilityElementsHidden)
}
#endif
