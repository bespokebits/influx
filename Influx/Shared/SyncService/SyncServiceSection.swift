import SwiftUI
import InfluxKit

/// Influx Sync on the Sources screen, named Influx Cloud to the reader
/// (ADR 0045): an optional improvement over iCloud, said first; whether
/// this device is signed in to the server, Sign in with Apple and Sign
/// Out, the switch that reads the reader's feeds through the server for
/// every device, what the server sees (the places it carries, sealed, ADR
/// 0053), and deleting the reader's data there. It shows only in a build
/// that names a server (`SyncService`).
struct SyncServiceSection: View {
    @Bindable var service: SyncService
    @State private var confirmsDelete = false

    static let title = "Influx Cloud"
    static let lead = "Improve syncing performance with Influx Cloud."
    static let about = "Influx already syncs through iCloud without it. Influx Cloud fetches your RSS feeds once for all your devices, so they don’t each fetch every feed themselves."
    static let switchTitle = "Read feeds through Influx Cloud"
    static let everyDevice = "The switch is the same on all your devices."
    static let otherDevices = "A device that isn’t signed in keeps fetching its feeds itself."
    static let sees = "Influx Cloud sees the feeds you follow and when your devices ask for them. It also carries your place in each timeline from device to device, sealed with a key in your iCloud Keychain, so it can’t see what you read or where you are."
    static let deleteTitle = "Delete your Influx Cloud data?"
    static let deleteMessage = "Influx Cloud deletes your feed list and your sealed places, and signs out every device. Your feeds stay on your devices. You sign in with Apple once more to confirm that it’s you."
    static let appleFailedTitle = "Sign in with Apple didn’t finish"
    static let appleFailedMessage = "You can still delete your data. Influx then stays in the Sign in with Apple list of your Apple Account until you remove it there, in your Apple Account settings."

    var body: some View {
        Section {
            SyncServiceLabel(title: Self.title)
                .padding(.top, 14)
                .padding(.bottom, 2)
                .listRowSeparator(.visible, edges: .bottom)
                .listRowSeparator(.hidden, edges: .top)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.lead)
                    .accessibilityIdentifier("sync-service-lead")
                Text(Self.about)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)
            signInRow
            if let panel = service.subscriptionPanel {
                SyncSubscriptionRows(service: service, panel: panel)
            }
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
                    Text("Delete My Influx Cloud Data…")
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
                SignInWithAppleButton(isEnabled: service.working == nil) { Task { await service.signIn() } }
            case nil:
                EmptyView()
            }
        }
        .padding(.vertical, 4)
        // The subscription is read again each time the section shows.
        .task(id: service.isSignedIn) { await service.readSubscription() }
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
        case true?: "This \(SyncService.device) is signed in to Influx Cloud."
        case false?: "This \(SyncService.device) isn’t signed in to Influx Cloud."
        case nil: " "
        }
    }

    static func progress(_ work: SyncService.Work) -> String {
        switch work {
        case .signingIn: "Signing in…"
        case .signingOut: "Signing out…"
        case .deleting: "Deleting…"
        case .switching: "Changing the setting…"
        case .subscribing: "Subscribing…"
        case .restoring: "Restoring purchases…"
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

/// The subscription's rows (ADR 0051): what `SubscriptionPanel` says, the
/// offer with the App Store's name, price and period before Subscribe, the
/// terms of use and privacy policy, and the buttons.
private struct SyncSubscriptionRows: View {
    @Bindable var service: SyncService
    let panel: SubscriptionPanel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(panel.lines.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("sync-subscription-line")
            }
            if let offer = panel.offer {
                VStack(alignment: .leading, spacing: 2) {
                    Text(offer.title)
                        .font(.callout.weight(.semibold))
                        .accessibilityIdentifier("sync-subscription-title")
                    Text(offer.terms)
                        .font(.footnote)
                        .accessibilityIdentifier("sync-subscription-terms")
                    Text(offer.buys)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                if let terms = service.selling?.terms, let privacy = service.selling?.privacy {
                    HStack(spacing: 16) {
                        Link("Terms of Use", destination: terms)
                        Link("Privacy Policy", destination: privacy)
                    }
                    .font(.footnote)
                }
            }
            if !panel.actions.isEmpty {
                // Wraps on a narrow screen rather than squeezing the titles.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { buttons }
                    VStack(alignment: .leading, spacing: 8) { buttons }
                }
            }
        }
        .padding(.vertical, 4)
        .listRowSeparator(.hidden)
    }

    @ViewBuilder private var buttons: some View {
        ForEach(panel.actions, id: \.self) { action in
            Button(SubscriptionPanel.title(action)) { Task { await perform(action) } }
                .buttonStyle(PillButtonStyle())
                .disabled(service.working != nil)
                .accessibilityIdentifier("sync-subscription-\(action.rawValue)")
        }
    }

    private func perform(_ action: SubscriptionPanel.Action) async {
        switch action {
        case .subscribe, .subscribeAgain: await service.subscribe()
        case .restore: await service.restorePurchases()
        case .manage: await service.manageSubscription()
        case .tryAgain: await service.readSubscription()
        }
    }
}
