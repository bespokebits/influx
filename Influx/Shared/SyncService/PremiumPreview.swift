import SwiftUI

/// A switch, in Influx Preview only, that shows the app as it is without
/// Influx Premium: the way the Mac download is (ADR 0062), where the build
/// names no server. It lets one install be tried both ways.
///
/// Off is the same as a build with no server: no section in Settings, no
/// session read, no feeds or places through the server. Nothing is signed
/// out or deleted, so on again finds everything as it was. The app is made
/// around the service when it opens, so a change waits for the next launch.
@MainActor
enum PremiumPreview {
    static let previewBundleID = "dev.bespokebits.influx.preview"
    /// The defaults key. Absent, Premium is on, as in Influx itself.
    static let offKey = "InfluxPreviewPremiumOff"

    /// Whether this app has the switch: Influx Preview, in a build that names
    /// a server. Without one there is nothing to turn off.
    static var isOffered: Bool {
        isOffered(bundleID: Bundle.main.bundleIdentifier,
                  server: SyncService.server(from: Bundle.main.object(forInfoDictionaryKey: SyncService.serverInfoKey)))
    }

    static func isOffered(bundleID: String?, server: URL?) -> Bool {
        bundleID == previewBundleID && server != nil
    }

    /// Whether this app runs without Premium because of the switch.
    static var isOff: Bool { isOff(bundleID: Bundle.main.bundleIdentifier, defaults: .standard) }

    static func isOff(bundleID: String?, defaults: UserDefaults) -> Bool {
        bundleID == previewBundleID && defaults.bool(forKey: offKey)
    }
}

/// The switch, at the end of the sync section.
struct PremiumPreviewToggle: View {
    @AppStorage(PremiumPreview.offKey) private var isOff = false
    /// What this launch runs with, which the switch can't change.
    private let wasOff = PremiumPreview.isOff

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            FlatToggle(isOn: Binding(get: { !isOff }, set: { isOff = !$0 })) { Text("Try Influx with Premium") }
                .accessibilityIdentifier("premium-preview")
            Text(isOff == wasOff ? "Only Influx Preview has this switch." : "Quit Influx Preview and open it again to see the change.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}
