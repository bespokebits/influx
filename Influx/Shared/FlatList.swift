// The flat list Settings and the views' editors are made of (ADR 0060):
// rows straight on paper, small-capitals labels over the sections and a
// hairline between rows, in place of the system's grey grouped form.
import SwiftUI

/// A small-capitals section label, with a count when it has one.
struct SectionLabel: View {
    let title: String
    var count: Int?

    var body: some View {
        HStack(spacing: 6) {
            Text(title.uppercased())
                .foregroundStyle(.secondary)
            if let count {
                Text("\(count)")
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.caption.weight(.semibold))
        .tracking(0.9)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    /// A section label as a row of its own, so its hairline is drawn and
    /// placed like the rows' own: from edge to edge.
    func labelRow() -> some View {
        padding(.top, 14)
            .padding(.bottom, 2)
            .listRowSeparator(.visible, edges: .bottom)
            .listRowSeparator(.hidden, edges: .top)
            .flatRow()
    }

    /// The hairline between rows, from edge to edge.
    @ViewBuilder func flatRow() -> some View {
        #if os(macOS)
        // The Mac runs the line on to the list's edge; it ends with the row.
        frame(maxWidth: .infinity, alignment: .leading)
            .listRowSeparatorTint(Color.paint(Broadsheet.rule))
            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
            .alignmentGuide(.listRowSeparatorTrailing) { $0.width }
        #else
        listRowSeparatorTint(Color.paint(Broadsheet.rule))
            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        #endif
    }

    /// A section on paper, whose label draws its own hairline.
    func flatSection() -> some View {
        listSectionSeparator(.hidden)
            .listRowBackground(Color.paint(Broadsheet.paper))
    }

    /// The list itself.
    func flatList() -> some View {
        listStyle(.plain)
            .scrollContentBackground(.hidden)
            #if os(macOS)
            // With the row's own 8 points, the footer's margin. A Mac list
            // ignores content margins.
            .safeAreaPadding(.horizontal, MacSheetMetrics.margin - 8)
            #endif
    }

    /// A quiet line under a section's rows.
    func flatNote() -> some View {
        font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .listRowSeparator(.hidden)
    }
}

/// The heading at the top of a flat list, in place of a navigation title.
struct FlatHeading: View {
    let title: String
    var id: String?

    var body: some View {
        Text(title)
            .font(.system(size: size, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier(id ?? "sheet-title")
            .padding(.top, 8)
            .padding(.bottom, 6)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.paint(Broadsheet.paper))
    }

    // Sized for the design, and scaled with the reader's text size.
    #if os(iOS)
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 36
    #else
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 30
    #endif
}

extension Text {
    /// What a text field says while it is empty: lighter than what is typed
    /// in it, which the Mac's own isn't on paper.
    static func placeholder(_ words: String) -> Text {
        Text(words).foregroundStyle(Color.paint(Broadsheet.ink2).opacity(0.6))
    }
}

/// A switch whose words take the row's width, so it sits at the far edge on
/// the Mac too, where a list's own toggles are checkboxes beside them.
struct FlatToggle<Label: View>: View {
    let isOn: Binding<Bool>
    @ViewBuilder let label: Label

    var body: some View {
        Toggle(isOn: isOn) {
            label.frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .tint(Color.paint(Broadsheet.switchOn))
    }
}

/// A sheet made of a flat list: its heading, the caller's sections, and the
/// button that finishes, with Cancel beside it where there is something to
/// cancel. The buttons are in the bar on iPhone and iPad. On the Mac they
/// are in a paper footer: the sheet's own toolbar draws white whatever is
/// behind it.
struct FlatSheet<Content: View>: View {
    let title: String
    let confirmTitle: String
    let confirmID: String
    var canConfirm = true
    /// Nil where the sheet saves as it goes, so there is nothing to cancel.
    var cancel: (() -> Void)?
    let confirm: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                List {
                    FlatHeading(title: title)
                    content
                }
                .flatList()
                .flatButtons()
                #if os(macOS)
                Rectangle()
                    .fill(Color.paint(Broadsheet.rule))
                    .frame(height: 1)
                HStack(spacing: 10) {
                    Spacer()
                    if let cancel {
                        Button("Cancel", action: cancel)
                            .buttonStyle(PillButtonStyle(verticalPadding: 6))
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("sheet-cancel")
                    }
                    Button(confirmTitle, action: confirm)
                        .buttonStyle(InkButtonStyle())
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier(confirmID)
                        .disabled(!canConfirm)
                }
                .padding(.horizontal, MacSheetMetrics.margin)
                .padding(.vertical, 12)
                #endif
            }
            .background(Color.paint(Broadsheet.paper))
            // Named for the system; the heading in the list stands in for it
            // on screen.
            .navigationTitle(title)
            .toolbar(removing: .title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color.paint(Broadsheet.paper), for: .navigationBar)
            .toolbar {
                if let cancel {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: cancel)
                            .buttonStyle(BarButtonStyle())
                            .accessibilityIdentifier("sheet-cancel")
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmTitle, action: confirm)
                        .buttonStyle(BarButtonStyle(confirms: true))
                        .accessibilityIdentifier(confirmID)
                        .disabled(!canConfirm)
                }
                .sharedBackgroundVisibility(.hidden)
            }
            #endif
        }
        .tint(Color.paint(Broadsheet.ink))
        .presentationBackground(Color.paint(Broadsheet.paper))
    }
}
