// Updates for the Mac app that people download outside the App Store
// (ADR 0062), through Sparkle, in a framework of its own. Only the direct
// build has this framework and Sparkle in it (project-direct.yml): the App
// Store and TestFlight update the app themselves, and refuse one that does.
//
// The app finds these functions with dlsym (the app's `Updates`), after the
// first screen, so Sparkle stays out of launch. Sparkle reads everything
// else from the app's Info.plist: the feed's address, the public key that
// every update and the feed itself must be signed with, and that it checks
// on its own once a day.
import AppKit
import Sparkle

@MainActor private var updater: SPUStandardUpdaterController?

/// Starts the daily check. Call it on the main thread; calling it again does
/// nothing.
@_cdecl("influx_updates_start")
public func influx_updates_start() {
    MainActor.assumeIsolated {
        guard updater == nil else { return }
        updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    }
}

/// Checks now, and shows what it finds: Check for Updates… in the menu. Call
/// it on the main thread. While a check is under way it brings that one
/// forward.
@_cdecl("influx_updates_check")
public func influx_updates_check() {
    MainActor.assumeIsolated {
        influx_updates_start()
        updater?.checkForUpdates(nil)
    }
}
