import SwiftUI
import InfluxKit

/// Only Preview participates in the shared choice. The old per-device
/// defaults never enter iCloud, even on the first launch after upgrading.
@MainActor
enum PremiumPreview {
    static var isOffered: Bool {
        isOffered(bundleID: Bundle.main.bundleIdentifier, server: SyncService.configuredServer)
    }

    static func isOffered(bundleID: String?, server: URL?) -> Bool {
        bundleID == "dev.bespokebits.influx.preview" && server != nil
    }
}

/// Local information is available even in the Mac download, with no server.
struct PremiumRow: View {
    let service: SyncService?
    @State private var showsComparison = false

    static let refused = "Influx Premium isn’t available for this account. This device checks feeds directly and syncs through iCloud."

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(SyncServiceSection.title)
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("sync-service-title")
                Button {
                    showsComparison = true
                } label: {
                    Image(systemName: "info.circle")
                        .foregroundStyle(Color.paint(Broadsheet.ink2))
                        .padding(4)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Compare Influx and Influx Premium")
                .accessibilityIdentifier("sync-service-compare")
                .sheet(isPresented: $showsComparison) {
                    CloudComparisonSheet()
                }
                Spacer(minLength: 0)
                if let service, service.previewsPremium {
                    Toggle(SyncServiceSection.title, isOn: Binding(
                        get: { service.enabled },
                        set: { on in Task { await service.setPreviewPremium(on) } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(Color.paint(Broadsheet.switchOn))
                    .disabled(!service.choiceLoaded || service.working != nil)
                    .accessibilityIdentifier("premium-preview")
                }
            }
            if let service, let message = service.choiceError ?? (service.enabled && service.refused && service.isSignedIn == true ? Self.refused : nil) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("premium-status")
            }
        }
        .padding(.vertical, 4)
        .listRowSeparator(.hidden)
    }
}
