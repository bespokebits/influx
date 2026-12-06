import SwiftUI
import InfluxKit

/// Influx Sync on the Sources screen: whether this device is signed in to
/// the server, Sign in with Apple and Sign Out, the switch that reads the
/// reader's feeds through the server for every device, what the server
/// sees, and deleting the reader's data there. It shows only in a build
/// that names a server (`SyncService`).
struct SyncServiceSection: View {
    @Bindable var service: SyncService
    @State private var confirmsDelete = false

    static let title = "Influx Sync"
    static let switchTitle = "Read feeds through Influx Sync"
    static let everyDevice = "The switch is the same on all your devices."
    static let otherDevices = "A device that isn’t signed in keeps fetching its feeds itself."
    static let sees = "Influx Sync sees the feeds you follow and when your devices ask for them. It doesn’t see what you read or where you are in your timeline. Those stay in iCloud."
    static let deleteTitle = "Delete your Influx Sync data?"
    static let deleteMessage = "Influx Sync deletes your feed list and signs out every device. Your feeds stay on your devices. You sign in with Apple once more, so Influx Sync can also remove Influx from your Apple Account."
    static let appleFailedTitle = "Sign in with Apple didn’t finish"
    static let appleFailedMessage = "You can still delete your data. Influx then stays in the Sign in with Apple list of your Apple Account until you remove it there, in your Apple Account settings."

    var body: some View {
        Section {
            SyncServiceLabel(title: Self.title)
                .padding(.top, 14)
                .padding(.bottom, 2)
                .listRowSeparator(.visible, edges: .bottom)
                .listRowSeparator(.hidden, edges: .top)
            signInRow
            Toggle(isOn: Binding(get: { service.isOn }, set: { on in Task { await service.setOn(on) } })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.switchTitle)
                    Text(Self.everyDevice)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(Self.otherDevices)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            // A setting, so a switch on the Mac too, where a list's toggles
            // are otherwise checkboxes.
            .toggleStyle(.switch)
            // On only with a session here; off whenever.
            .disabled(service.working != nil || (!service.isOn && service.isSignedIn != true))
            .accessibilityIdentifier("sync-service-switch")
            Text(Self.sees)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .listRowSeparator(.hidden)
            if let notice = service.notice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(Color.paint(Broadsheet.ink))
                    .fixedSize(horizontal: false, vertical: true)
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("sync-service-notice")
            }
            if service.isSignedIn == true {
                Button(role: .destructive) { confirmsDelete = true } label: {
                    Text("Delete My Influx Sync Data…")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .disabled(service.working != nil)
                .accessibilityIdentifier("sync-service-delete")
                .confirmationDialog(Self.deleteTitle, isPresented: $confirmsDelete, titleVisibility: .visible) {
                    Button("Delete", role: .destructive) { Task { await service.delete() } }
                        .accessibilityIdentifier("sync-service-delete-confirm")
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(Self.deleteMessage)
                }
            }
        }
        .listRowSeparatorTint(Color.paint(Broadsheet.rule))
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        .listSectionSeparator(.hidden)
        .listRowBackground(Color.paint(Broadsheet.paper))
    }

    /// Whether this device is signed in, and the button that changes it.
    private var signInRow: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(statusLine)
                    .accessibilityIdentifier("sync-service-status")
                if let working = service.working {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(Self.progress(working))
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityElement(children: .combine)
                }
            }
            Spacer(minLength: 8)
            switch service.isSignedIn {
            case true?:
                Button("Sign Out") { Task { await service.signOut() } }
                    .buttonStyle(PillButtonStyle())
                    .disabled(service.working != nil)
                    .accessibilityIdentifier("sync-service-sign-out")
            case false?:
                Button { Task { await service.signIn() } } label: {
                    Label("Sign in with Apple", systemImage: "apple.logo")
                }
                .buttonStyle(SignInWithAppleStyle())
                .disabled(service.working != nil)
                .accessibilityIdentifier("sync-service-sign-in")
            case nil:
                EmptyView()
            }
        }
        .padding(.vertical, 4)
        // On this row, which is always there: the delete button it follows
        // from may be gone by the time it shows.
        .alert(Self.appleFailedTitle, isPresented: $service.offersDeleteWithoutApple) {
            Button("Delete Without It", role: .destructive) { Task { await service.deleteWithoutApple() } }
                .accessibilityIdentifier("sync-service-delete-without-apple")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Self.appleFailedMessage)
        }
    }

    private var statusLine: String {
        switch service.isSignedIn {
        case true?: "This \(SyncService.device) is signed in to Influx Sync."
        case false?: "This \(SyncService.device) isn’t signed in to Influx Sync."
        case nil: " "
        }
    }

    static func progress(_ work: SyncService.Work) -> String {
        switch work {
        case .signingIn: "Signing in…"
        case .signingOut: "Signing out…"
        case .deleting: "Deleting…"
        case .switching: "Changing the setting…"
        }
    }
}

/// The section's small-capitals label, as the Sources screen's others.
private struct SyncServiceLabel: View {
    let title: String

    var body: some View {
        Text(title.uppercased())
            .foregroundStyle(.secondary)
            .font(.caption.weight(.semibold))
            .tracking(0.9)
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Sign in with Apple, drawn by the app: the Apple logo and "Sign in with
/// Apple", black on a light screen and white on a dark one, in the
/// system's typeface, never smaller than 140 by 30 points. The system's
/// own button would link AuthenticationServices into the app, and with it
/// a thousand libraries at launch (`WebSignIn`).
///
/// This is not yet a button Apple's guidelines allow: a custom one must
/// use the logo artwork Apple gives out, not the system symbol, and keep
/// the title at 43% of the button's height. Before a build that shows
/// this section goes to App Review, show the system's button instead,
/// made by the framework that is loaded for the sign-in.
private struct SignInWithAppleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Drawn(configuration: configuration)
    }

    private struct Drawn: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            configuration.label
                .font(.callout.weight(.semibold))
                .fontDesign(.default)
                .foregroundStyle(scheme == .dark ? Color.black : Color.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .frame(minWidth: 140, minHeight: 30)
                .background(Capsule().fill(scheme == .dark ? Color.white : Color.black))
                .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
                .contentShape(Capsule())
        }
    }
}
