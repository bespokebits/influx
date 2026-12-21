import SwiftUI
import InfluxKit

/// Influx Sync in Settings, named Influx Cloud to the reader (ADR 0045,
/// influx-dev#518): what it improves, said first, with a comparison with
/// iCloud behind the info button; reading progress, which it carries
/// sealed (ADR 0053, 0057); whether this device is signed in, with Sign in
/// with Apple and Sign Out; the subscription; and deleting the reader's
/// data there. The switch that checks feeds through it lives with the
/// feeds (`FeedUpdatesToggle`). It shows only in a build that names a
/// server (`SyncService`).
struct SyncServiceSection: View {
    @Bindable var service: SyncService
    @State private var confirmsDelete = false
    @State private var showsComparison = false

    static let title = "Influx Cloud"
    static let lead = "Improve syncing and timeline accuracy by enabling Influx Cloud."
    static let progressTitle = "Reading progress"
    static let progressOn = "Switch devices without losing your place in Bluesky, Mastodon, or RSS feeds."
    static let progressPrivate = "Your progress is encrypted. Social posts and sign-ins stay on your devices."
    static let progressOff = "iCloud keeps your place on your other devices. Influx Cloud brings it there sooner."
    static let everyDevice = "iCloud Keychain signs in your other devices automatically."
    static let deleteTitle = "Delete your Influx Cloud data?"
    static let deleteMessage = "Influx Cloud deletes your feed list, sealed places and encrypted timeline history, and signs out every device. Your feeds stay on your devices. You sign in with Apple once more to confirm that it’s you."
    static let appleFailedTitle = "Sign in with Apple didn’t finish"
    static let appleFailedMessage = "You can still delete your data. Influx then stays in the Sign in with Apple list of your Apple Account until you remove it there, in your Apple Account settings."

    var body: some View {
        Section {
            HStack(alignment: .firstTextBaseline) {
                SyncServiceLabel(title: Self.title)
                Spacer()
                if service.isSignedIn == true {
                    Text("Signed in")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("sync-service-signed-in")
                }
            }
            .padding(.top, 14)
            .padding(.bottom, 2)
            .listRowSeparator(.visible, edges: .bottom)
            .listRowSeparator(.hidden, edges: .top)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(Self.lead)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("sync-service-lead")
                Button {
                    showsComparison = true
                } label: {
                    Image(systemName: "info.circle")
                        .foregroundStyle(Color.paint(Broadsheet.ink2))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Compare iCloud and Influx Cloud")
                .accessibilityIdentifier("sync-service-compare")
                // On the button, as the delete dialog is: a list's section
                // doesn't reliably present what is attached to it.
                .sheet(isPresented: $showsComparison) {
                    CloudComparisonSheet(sold: service.selling != nil)
                }
            }
            .padding(.vertical, 4)
            .listRowSeparator(.hidden)
            readingProgress
            signInRow
            if let panel = service.subscriptionPanel {
                SyncSubscriptionRows(service: service, panel: panel)
            }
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

    /// Reading progress: automatic once this device is signed in, iCloud
    /// alone until then.
    private var readingProgress: some View {
        let on = service.isSignedIn == true
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(Self.progressTitle)
                    .fontWeight(.medium)
                Spacer()
                Text(on ? "Automatic" : "iCloud only")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("sync-service-progress")
            }
            Text(on ? Self.progressOn : Self.progressOff)
                .font(.footnote)
                .foregroundStyle(.secondary)
            if on {
                Text(Self.progressPrivate)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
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
        case true?: "This \(SyncService.device) is signed in. \(Self.everyDevice)"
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

/// The section's small-capitals label, as Settings' others.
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

/// "Check feeds with Influx Cloud", with the feeds in Settings: one check
/// for every device, or each device checking its own. Reading progress
/// syncs either way.
struct FeedUpdatesToggle: View {
    @Bindable var service: SyncService

    static let title = "Check feeds with Influx Cloud"
    static let on = "One check updates all your devices. Influx Cloud can see which feeds you follow and when you check them."
    static let off = "Each device checks feeds directly. Your reading progress still syncs."

    var body: some View {
        Toggle(isOn: Binding(get: { service.isOn }, set: { on in Task { await service.setOn(on) } })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.title)
                Text(service.isOn ? Self.on : Self.off)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // A setting, so a switch on the Mac too, where a list's toggles
        // are otherwise checkboxes.
        .toggleStyle(.switch)
        // On only with a session here; off whenever.
        .disabled(service.working != nil || (!service.isOn && service.isSignedIn != true))
        .accessibilityIdentifier("sync-service-switch")
    }
}

/// What Influx Cloud adds to iCloud, row by row, behind the info button.
struct CloudComparisonSheet: View {
    /// Whether this build sells Influx Cloud, so it has a price to name.
    let sold: Bool
    @Environment(\.dismiss) private var dismiss

    struct Row: Identifiable {
        let topic: String
        let iCloud: String
        let cloud: String
        var id: String { topic }
    }

    static let rows = [
        Row(topic: "Your place on other devices", iCloud: "Arrives in seconds to minutes", cloud: "Arrives in moments"),
        Row(topic: "Posts you already passed", iCloud: "Can show up again as new", cloud: "Stay behind you for a week"),
        Row(topic: "RSS feeds", iCloud: "Each device checks its own", cloud: "Checked once, in the same order everywhere (optional)"),
        Row(topic: "Your reading progress", iCloud: "Kept in your iCloud", cloud: "Encrypted; Influx Cloud can’t read it"),
    ]
    static let price = Row(topic: "Price", iCloud: "Free", cloud: "Subscription")
    static let footer = "Influx Cloud works alongside iCloud. Your views, bookmarks and settings still sync through iCloud."

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 0) {
                        GridRow {
                            Text("")
                            Text("iCloud").fontWeight(.semibold)
                            Text("Influx Cloud").fontWeight(.semibold)
                        }
                        .font(.subheadline)
                        .padding(.bottom, 10)
                        ForEach(sold ? Self.rows + [Self.price] : Self.rows) { row in
                            Divider().gridCellColumns(3).overlay(Color.paint(Broadsheet.rule))
                            GridRow(alignment: .firstTextBaseline) {
                                Text(row.topic).fontWeight(.medium)
                                Text(row.iCloud).foregroundStyle(.secondary)
                                Text(row.cloud)
                            }
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 10)
                            .accessibilityElement(children: .combine)
                        }
                    }
                    Text(Self.footer)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 16)
                }
                .padding(20)
            }
            // On the scroll view alone, so Done keeps its own identifier.
            .accessibilityIdentifier("cloud-comparison")
            .foregroundStyle(Color.paint(Broadsheet.ink))
            .background(Color.paint(Broadsheet.paper))
            .navigationTitle("iCloud and Influx Cloud")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("compare-done")
                }
            }
        }
        .tint(Color.paint(Broadsheet.ink))
        .presentationDetents([.medium, .large])
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 360)
        #endif
    }
}
