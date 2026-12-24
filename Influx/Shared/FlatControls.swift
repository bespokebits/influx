// Flat controls for the places where the system draws a raised button
// (ADR 0060): bar buttons sit on glass, the Mac gives a plain button a
// bezel, and alerts and confirmation dialogs draw their own glass panel.
// Everything here is ink on paper, with a hairline at most.
import SwiftUI

/// A button in a sheet's bar: ink on the bar on iPhone and iPad; the same
/// two capsules as `MacSheet`'s footer on the Mac. The toolbar item that
/// holds it also needs `.sharedBackgroundVisibility(.hidden)`, which takes
/// the glass from under it.
struct BarButtonStyle: ButtonStyle {
    /// The button that finishes or goes on, as against Cancel.
    var confirms = false

    func makeBody(configuration: Configuration) -> some View {
        #if os(macOS)
        if confirms {
            InkButtonStyle().makeBody(configuration: configuration)
        } else {
            PillButtonStyle(verticalPadding: 6).makeBody(configuration: configuration)
        }
        #else
        BarLabel(configuration: configuration, confirms: confirms)
        #endif
    }

    #if os(iOS)
    /// A view of its own, to know whether the button is enabled.
    private struct BarLabel: View {
        let configuration: Configuration
        let confirms: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.body.weight(confirms ? .semibold : .regular))
                .foregroundStyle(Color.paint(Broadsheet.ink))
                .padding(.horizontal, 4)
                .frame(minWidth: 44, minHeight: 44)
                // The bar asks for the least width, and would get only 44.
                .fixedSize()
                .contentShape(Rectangle())
                .opacity(isEnabled ? (configuration.isPressed ? 0.5 : 1) : 0.35)
        }
    }
    #endif
}

extension View {
    /// Takes the bezel off every plain button inside on the Mac. On iPhone
    /// and iPad a plain button in a list is already flat, and its whole row
    /// takes the tap, so nothing changes there.
    @ViewBuilder func flatButtons() -> some View {
        #if os(macOS)
        buttonStyle(InkTextButtonStyle())
        #else
        self
        #endif
    }

    /// The back button of a pushed page, without the system's glass.
    func flatBackButton() -> some View { modifier(FlatBackButton()) }

    /// Asks before something happens, in place of the system's alert or
    /// confirmation dialog.
    func flatConfirmation(_ title: String, isPresented: Binding<Bool>, message: String? = nil, confirm: String,
                          confirmID: String, isDestructive: Bool = true, action: @escaping () -> Void) -> some View {
        sheet(isPresented: isPresented) {
            ConfirmationSheet(title: title, message: message, confirm: confirm, confirmID: confirmID,
                              isDestructive: isDestructive, action: action)
        }
    }
}

#if os(macOS)
/// A button in a form: its words in ink, red for one that deletes.
private struct InkTextButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { InkText(configuration: configuration) }

    /// A view of its own, to know whether the button is enabled.
    private struct InkText: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .foregroundStyle(Color.paint(configuration.role == .destructive ? Broadsheet.alarm : Broadsheet.ink))
                .contentShape(Rectangle())
                .opacity(isEnabled ? (configuration.isPressed ? 0.5 : 1) : 0.35)
        }
    }
}
#endif

private struct FlatBackButton: ViewModifier {
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden()
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.backward").fontWeight(.medium)
                    }
                    .buttonStyle(FlatButtonStyle())
                    .accessibilityLabel("Back")
                    .accessibilityIdentifier("page-back")
                }
                .sharedBackgroundVisibility(.hidden)
            }
            #if os(iOS)
            .background(SwipeBack())
            #endif
    }
}

#if os(iOS)
/// Hiding the system's back button also switches off the swipes that go
/// back, so a pushed page allows them while it is on screen. The system has
/// them back when the page leaves: on the first page they must not begin.
private struct SwipeBack: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Holder { Holder() }
    func updateUIViewController(_ holder: Holder, context: Context) {}

    final class Holder: UIViewController {
        private var allowances: [Allowance] = []

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let navigation = navigationController else { return }
            allowances = [navigation.interactivePopGestureRecognizer, navigation.interactiveContentPopGestureRecognizer]
                .compactMap { $0.map { Allowance(swipe: $0, navigation: navigation) } }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            allowances.forEach { $0.end() }
            allowances = []
        }
    }

    /// One swipe's delegate in place of the system's own. It passes nothing
    /// on: the system refuses the touch while its button is hidden.
    final class Allowance: NSObject, UIGestureRecognizerDelegate {
        private weak var swipe: UIGestureRecognizer?
        private weak var navigation: UINavigationController?
        private weak var system: UIGestureRecognizerDelegate?

        init(swipe: UIGestureRecognizer, navigation: UINavigationController) {
            self.swipe = swipe
            self.navigation = navigation
            // The page below may still hold it while this one arrives.
            system = (swipe.delegate as? Allowance)?.system ?? swipe.delegate
            super.init()
            swipe.delegate = self
            swipe.isEnabled = true
        }

        func end() {
            if let swipe, swipe.delegate === self { swipe.delegate = system }
        }

        func gestureRecognizerShouldBegin(_ swipe: UIGestureRecognizer) -> Bool {
            (navigation?.viewControllers.count ?? 0) > 1
        }
    }
}
#endif

/// A question with a way out: its title, a line of explanation, Cancel and
/// the button that goes on. Red ink marks one that deletes or signs out.
private struct ConfirmationSheet: View {
    let title: String
    let message: String?
    let confirm: String
    let confirmID: String
    let isDestructive: Bool
    let action: () -> Void
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @State private var height: CGFloat = 240
    #endif

    var body: some View {
        #if os(macOS)
        MacSheet(title: title, cancelID: "confirmation-cancel", cancel: { dismiss() }) {
            if let message {
                Text(message)
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, MacSheetMetrics.margin)
                    .padding(.bottom, 18)
            }
        } confirm: {
            Button(confirm, action: go)
                .buttonStyle(InkButtonStyle(destructive: isDestructive))
                .accessibilityIdentifier(confirmID)
        }
        .frame(width: 400)
        .fixedSize(horizontal: false, vertical: true)
        #else
        // Scrolls only where the largest text sizes need more than a screen.
        ScrollView {
            question
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.height(height)])
        // iPad ignores the detent: its sheet takes the question's own size.
        .presentationSizing(.fitted)
        .presentationBackground(Color.paint(Broadsheet.paper))
        #endif
    }

    #if os(iOS)
    private var question: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(.title3, design: .serif, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if let message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(Color.paint(Broadsheet.ink2))
            }
            VStack(spacing: 10) {
                Button(role: isDestructive ? .destructive : nil, action: go) {
                    Text(confirm).frame(maxWidth: .infinity)
                }
                .buttonStyle(WideButtonStyle(fill: isDestructive ? Broadsheet.alarm : Broadsheet.ink))
                .accessibilityIdentifier(confirmID)
                Button { dismiss() } label: {
                    Text("Cancel").frame(maxWidth: .infinity)
                }
                .buttonStyle(WideButtonStyle(fill: nil))
                .accessibilityIdentifier("confirmation-cancel")
            }
            .padding(.top, 12)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 24)
        .padding(.top, 28)
        .padding(.bottom, 16)
        .frame(idealWidth: 400, maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(Color.paint(Broadsheet.ink))
    }
    #endif

    private func go() {
        dismiss()
        action()
    }
}

#if os(iOS)
/// A full-width button in a confirmation: filled, or a hairline outline.
private struct WideButtonStyle: ButtonStyle {
    let fill: PlatformColor?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(Color.paint(fill == nil ? Broadsheet.ink : Broadsheet.paper))
            .padding(.vertical, 13)
            .background(Capsule(style: .circular).fill(fill.map(Color.paint) ?? .clear))
            .overlay(Capsule(style: .circular).strokeBorder(fill == nil ? Color.paint(Broadsheet.rule) : .clear))
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Capsule(style: .circular))
    }
}
#endif

/// A choice of one from a few. The Mac draws a picker as a raised pop-up
/// button, so there it is a flat menu beside its label.
struct FlatPicker<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(value: Value, name: String)]

    var body: some View {
        #if os(macOS)
        LabeledContent(title) {
            Menu {
                picker.pickerStyle(.inline).labelsHidden()
            } label: {
                HStack(spacing: 4) {
                    Text(options.first { $0.value == selection }?.name ?? "")
                    Image(systemName: "chevron.up.chevron.down").imageScale(.small)
                }
                .foregroundStyle(Color.paint(Broadsheet.ink))
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        #else
        picker
        #endif
    }

    private var picker: some View {
        Picker(title, selection: $selection) {
            ForEach(options, id: \.value) { Text($0.name).tag($0.value) }
        }
    }
}
