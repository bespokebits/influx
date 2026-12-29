import SwiftUI
import InfluxKit

@main
struct InfluxApp: App {
    @State private var app = AppModel.launch()

    #if os(macOS)
    @NSApplicationDelegateAdaptor(TerminationDelegate.self) private var termination
    #endif

    static let windowID = "timeline"

    var body: some Scene {
        WindowGroup(id: Self.windowID) {
            if AppSettings.isUnitTestHost {
                // Hosting unit tests: an empty window, with nothing running.
                Color.clear
            } else {
                RootView(app: app) { app = AppModel.launch() }
                    #if os(macOS)
                    .onAppear {
                        termination.putAway = { [weak app] in
                            // Beside the reading place, not before it: quit
                            // waits at most 2 seconds for both.
                            let diagnostics = Task { await DiagnosticsSharing.shared.flush() }
                            await app?.putAway()
                            await diagnostics.value
                        }
                    }
                    // A link opened while a window is open goes to it, not
                    // to a new window.
                    .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                    // Never narrower than the Desk (ADR 0059): the Mac
                    // has no iPhone layout to fall back on.
                    .frame(minWidth: DeskLayout.narrowestDesk, minHeight: 420)
                    #endif
            }
        }
        #if os(macOS)
        // Unit and in-process picture tests supply their own views.
        .defaultLaunchBehavior(AppSettings.isUnitTestHost ? .suppressed : .automatic)
        .restorationBehavior(AppSettings.isUnitTestHost ? .disabled : .automatic)
        #endif
        .commands {
            // Show and hide the Desk's sidebar (⌃⌘S).
            SidebarCommands()
            SourcesCommands(requests: app.sourcesRequests)
            TimelineCommands(app: app)
            ItemCommands()
            #if os(macOS)
            SettingsCommands(app: app)
            // The standard panel, with the build and commit in the version
            // line (an empty .version drops the panel's own "(1)").
            HelpCommands()
            CommandGroup(replacing: .appInfo) {
                Button("About Influx") {
                    NSApplication.shared.orderFrontStandardAboutPanel(options: [.applicationVersion: BuildInfo.versionLine, .version: ""])
                }
                // Only in the copy downloaded outside the App Store.
                if Updates.areOffered {
                    Button("Check for Updates…") { Updates.check() }
                }
            }
            #endif
        }
    }
}
