// What a tap on a row's received time opens (#415): in a few short plain
// sentences, when the row got here and why it sits where it does. Row
// Details, with every record behind it, is one step further on.
import SwiftUI
import InfluxKit

struct ArrivalSheet: View {
    let store: InfluxStore
    let row: TimelineRow
    var close: () -> Void
    @State private var explanation: ArrivalExplanation?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let explanation {
                        ForEach(Array(explanation.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                            Text(paragraph)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text("Loading…").foregroundStyle(.secondary)
                    }
                    NavigationLink("Row Details") {
                        RowDetailsScreen(store: store, row: row, close: close).flatBackButton()
                    }
                    .buttonStyle(.borderless)
                    .padding(.top, 8)
                    .accessibilityIdentifier("arrival-row-details")
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .accessibilityIdentifier("arrival-text")
            }
            .background(Color.paint(Broadsheet.paper))
            .navigationTitle(explanation?.title ?? (row.isLate ? "Why is this time yellow?" : "Why this time?"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .paperBar()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: close)
                        .buttonStyle(BarButtonStyle(confirms: true))
                        .accessibilityIdentifier("arrival-done")
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .presentationBackground(Color.paint(Broadsheet.paper))
        .task { explanation = await Self.explanation(of: row, in: store) }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 480, minHeight: 320, idealHeight: 420)
        #endif
    }

    /// The explanation, naming this device, with each time as the row
    /// writes it and its day only when that isn't today.
    nonisolated static func explanation(of row: TimelineRow, in store: InfluxStore) async -> ArrivalExplanation? {
        let facts = await store.arrivalFacts(for: row)
        #if os(macOS)
        let device = "this Mac"
        #else
        let device = "this iPhone"
        #endif
        return ArrivalExplanation.make(row, facts: facts, device: device) { date in
            Calendar.current.isDateInToday(date)
                ? date.formatted(date: .omitted, time: .shortened)
                : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        }
    }
}
