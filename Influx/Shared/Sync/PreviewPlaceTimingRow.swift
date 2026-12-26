import InfluxKit
import SwiftUI

/// Reads the local report on opening. No refresh task or sync request.
struct PreviewPlaceTimingRow: View {
    @State private var expanded = false
    @State private var report = ""
    @State private var copied = false

    var body: some View {
        if let timing = PreviewPlaceTiming.shared {
            DisclosureGroup("Place sync times · Preview", isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: report)
                        .font(.callout)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                    Button(copied ? "Copied" : "Copy summary") {
                        Pasteboard.copy(report)
                        copied = true
                    }
                    .buttonStyle(.borderless)
                    .disabled(report.isEmpty)
                    .accessibilityIdentifier("copy-place-times")
                }
                .padding(.vertical, 8)
            }
            .task(id: expanded) {
                copied = false
                report = expanded ? await timing.summary() : ""
            }
            .listRowSeparator(.hidden)
            .accessibilityIdentifier("preview-place-times")
        }
    }
}
