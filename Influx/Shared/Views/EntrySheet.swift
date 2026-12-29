import SwiftUI

/// A small sheet that asks for one thing, such as a feed's address or an
/// account's server: a title, the field and a quiet line under it, then
/// Cancel beside the button that goes on.
///
/// On the phone it is a form under a navigation bar. On the Mac the title
/// and the buttons are laid out here, on paper like Sources: the system's
/// own sheet ran the field to the sheet's edge with no margin (#309).
struct EntrySheet<Content: View>: View {
    let title: String
    /// The button that goes on: "Add", "Sign In".
    let confirmTitle: String
    let confirmID: String
    /// Whether the sheet is busy, which shows a spinner for the button.
    var isWorking = false
    var canConfirm = true
    let cancel: () -> Void
    let confirm: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        #if os(macOS)
        MacSheet(title: title, cancel: cancel) {
            VStack(alignment: .leading, spacing: 8) {
                content
            }
            .flatButtons()
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)
            .padding(.horizontal, MacSheetMetrics.margin)
            .padding(.bottom, 18)
        } confirm: {
            if isWorking {
                ProgressView()
                    .controlSize(.small)
                    .padding(.horizontal, 12)
            } else {
                Button(confirmTitle, action: confirm)
                    .buttonStyle(InkButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier(confirmID)
                    .disabled(!canConfirm)
            }
        }
        .sheetMenus()
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
        #else
        NavigationStack {
            Form {
                content
            }
            .scrollContentBackground(.hidden)
            .background(Color.paint(Broadsheet.paper))
            .paperBar()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: cancel)
                        .buttonStyle(BarButtonStyle())
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    if isWorking {
                        ProgressView()
                    } else {
                        Button(confirmTitle, action: confirm)
                            .buttonStyle(BarButtonStyle(confirms: true))
                            .accessibilityIdentifier(confirmID)
                            .disabled(!canConfirm)
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .presentationBackground(Color.paint(Broadsheet.paper))
        .sheetMenus()
        #endif
    }
}

#if os(macOS)
enum MacSheetMetrics {
    /// The space between a sheet's edge and what is in it.
    static let margin: CGFloat = 20
}

/// A Mac sheet on paper: a serif title, what the caller puts under it, and
/// a footer with Cancel and the caller's own button. The sheet's own
/// toolbar draws white whatever is behind it and leaves its content
/// without margins, so nothing here uses it.
struct MacSheet<Content: View, Confirm: View>: View {
    let title: String
    var cancelID: String?
    let cancel: () -> Void
    @ViewBuilder let content: Content
    @ViewBuilder let confirm: Confirm

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.system(size: titleSize, weight: .medium, design: .serif))
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, MacSheetMetrics.margin)
                .padding(.top, MacSheetMetrics.margin)
                .padding(.bottom, 12)
            content
            Rectangle()
                .fill(Color.paint(Broadsheet.rule))
                .frame(height: 1)
            HStack(spacing: 10) {
                Spacer()
                Button("Cancel", action: cancel)
                    .buttonStyle(PillButtonStyle(verticalPadding: 6))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(cancelID ?? "sheet-cancel")
                confirm
            }
            .padding(.horizontal, MacSheetMetrics.margin)
            .padding(.vertical, 12)
        }
        .background(Color.paint(Broadsheet.paper))
        .tint(Color.paint(Broadsheet.ink))
        .presentationBackground(Color.paint(Broadsheet.paper))
    }

    // Sized for the design, and scaled with the reader's text size.
    @ScaledMetric(relativeTo: .title2) private var titleSize: CGFloat = 20
}

/// The Mac sheets' main button: ink on paper.
struct InkButtonStyle: ButtonStyle {
    /// Red for one that deletes or signs out.
    var destructive = false

    func makeBody(configuration: Configuration) -> some View {
        InkLabel(configuration: configuration, destructive: destructive)
    }

    /// A view of its own, to know whether the button is enabled.
    private struct InkLabel: View {
        let configuration: Configuration
        let destructive: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.callout.weight(.semibold))
                .foregroundStyle(Color.paint(Broadsheet.paper))
                .padding(.horizontal, 18)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.paint(destructive ? Broadsheet.alarm : Broadsheet.ink)))
                .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.35)
                .contentShape(Capsule())
        }
    }
}
#endif

/// A quiet capsule button: a hairline outline, or a wash fill for the
/// one that adds.
struct PillButtonStyle: ButtonStyle {
    var filled = false
    var verticalPadding: CGFloat = 5

    func makeBody(configuration: Configuration) -> some View {
        PillLabel(configuration: configuration, filled: filled, verticalPadding: verticalPadding)
    }

    /// A view of its own, to know whether the button is enabled.
    private struct PillLabel: View {
        let configuration: Configuration
        let filled: Bool
        let verticalPadding: CGFloat
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.callout.weight(.medium))
                .foregroundStyle(Color.paint(Broadsheet.ink))
                .padding(.horizontal, 12)
                .padding(.vertical, verticalPadding)
                // Circular ends: drawn in-process on the Mac, the default
                // capsule's outline showed a short straight tick at each side.
                .background(Capsule(style: .circular).fill(filled ? Color.paint(Broadsheet.wash) : .clear))
                .overlay(Capsule(style: .circular).strokeBorder(Color.paint(Broadsheet.rule)))
                .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.35)
                .contentShape(Capsule(style: .circular))
        }
    }
}

/// A button that floats over the timeline or a picture, as the unread
/// pill does: ink, with paper text, and no glass (influx-dev#518).
struct InkPillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color.paint(Broadsheet.paper))
            .padding(.horizontal, 15)
            .padding(.vertical, 7)
            .background(Capsule(style: .circular).fill(Color.paint(Broadsheet.ink)))
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Capsule(style: .circular))
    }
}

/// A flat action in a header: ink on the bar, no border or glass, with
/// room to tap.
struct FlatButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.paint(Broadsheet.ink))
            .padding(.horizontal, 8)
            #if os(iOS)
            .frame(minWidth: 44, minHeight: 44)
            #else
            .frame(minWidth: 28, minHeight: 28)
            #endif
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.5 : 1)
    }
}
