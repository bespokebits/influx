import SwiftUI
import InfluxKit

/// Influx Sync in Settings, named Influx Premium to the reader (ADR 0045,
/// influx-dev#518, #548): its pitch, with a comparison with iCloud behind
/// the info button; the price before signing in; what carries the reading
/// place now, sealed when it is the server (ADR 0053, 0057); Sign in with
/// Apple or Sign Out; the subscription; and deleting the reader's data
/// there. The switch that checks feeds through it lives with the feeds
/// (`FeedUpdatesToggle`). It shows only in a build that names a server
/// (`SyncService`).
struct SyncServiceSection: View {
    @Bindable var service: SyncService
    @State private var confirmsDelete = false
    @State private var showsComparison = false

    static let title = "Influx Premium"
    static let lead = "Sync without the wait"
    static let deleteTitle = "Delete your Influx Premium data?"
    static let deleteMessage = "This deletes everything Influx Premium keeps for you and signs out every device. Your feeds stay on your devices. You’ll sign in with Apple once more to confirm it’s you."
    static let appleFailedTitle = "Sign in with Apple didn’t finish"
    static let appleFailedMessage = "You can still delete your data. Influx then stays in the Sign in with Apple list of your Apple Account until you remove it there, in your Apple Account settings."

    var body: some View {
        Section {
            SyncServiceLabel(title: Self.title)
                .padding(.top, 14)
                .padding(.bottom, 2)
                .listRowSeparator(.visible, edges: .bottom)
                .listRowSeparator(.hidden, edges: .top)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.lead)
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("sync-service-lead")
                    if let price = service.priceBeforeSigningIn {
                        Text(price)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("sync-service-price")
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Button {
                    showsComparison = true
                } label: {
                    Image(systemName: "info.circle")
                        .foregroundStyle(Color.paint(Broadsheet.ink2))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Compare iCloud and Influx Premium")
                .accessibilityIdentifier("sync-service-compare")
                // On the button, as the delete dialog is: a list's section
                // doesn't reliably present what is attached to it.
                .sheet(isPresented: $showsComparison) {
                    CloudComparisonSheet(sold: service.selling != nil, cost: SubscriptionPanel.cost(service.subscription))
                }
            }
            .padding(.vertical, 4)
            .listRowSeparator(.hidden)
            carrier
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
                    Text("Delete My Influx Premium Data…")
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

    /// What carries the reading place between devices now.
    private var carrier: some View {
        HStack {
            Text("Syncing through")
            Spacer()
            Text(service.servesReader ? Self.title : "iCloud")
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("sync-service-carrier")
    }

    /// Sign in with Apple, or that this device is signed in and Sign Out.
    private var signInRow: some View {
        HStack(alignment: .center, spacing: 12) {
            switch service.isSignedIn {
            case true?:
                Text("This \(SyncService.device) is signed in.")
                    .accessibilityIdentifier("sync-service-status")
            case false?:
                SignInWithAppleButton(isEnabled: service.working == nil) { Task { await service.signIn() } }
            case nil:
                Text(" ")
                    .accessibilityHidden(true)
            }
            if let working = service.working {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(Self.progress(working))
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 8)
            if service.isSignedIn == true {
                Button("Sign Out") { Task { await service.signOut() } }
                    .buttonStyle(PillButtonStyle())
                    .disabled(service.working != nil)
                    .accessibilityIdentifier("sync-service-sign-out")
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
        case .startTrial, .subscribe, .subscribeAgain: await service.subscribe()
        case .restore: await service.restorePurchases()
        case .manage: await service.manageSubscription()
        case .tryAgain: await service.readSubscription()
        }
    }
}

/// "Check feeds with Influx Premium", with the feeds in Settings: one check
/// for every device, or each device checking its own. Reading progress
/// syncs either way.
struct FeedUpdatesToggle: View {
    @Bindable var service: SyncService

    static let title = "Check feeds with Influx Premium"
    static let on = "Checked once for all your devices. Influx Premium can see which feeds you follow and when you check them."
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

/// What Influx Premium adds to iCloud, row by row, behind the info button.
struct CloudComparisonSheet: View {
    /// Whether this build sells Influx Premium, so it has a price to name.
    let sold: Bool
    /// "First month free, then" the price, when the App Store has answered.
    var cost: String?
    @Environment(\.dismiss) private var dismiss

    struct Row: Identifiable {
        let topic: String
        let iCloud: String
        let cloud: String
        var id: String { topic }
    }

    /// What the plan does, above the rows.
    static let pitch = "Your place reaches your other devices in moments, and posts you’ve read don’t come back as new."
    static let rows = [
        Row(topic: "Switching devices", iCloud: "Your place follows in seconds to minutes", cloud: "It follows in moments"),
        Row(topic: "Posts you’ve read", iCloud: "Can come back as new", cloud: "Stay read for a week"),
        Row(topic: "RSS feeds", iCloud: "Each device checks for itself", cloud: "Checked once for all of them, if you want"),
        Row(topic: "Privacy", iCloud: "Kept in your iCloud", cloud: "Encrypted, so we can’t read your progress"),
    ]
    static let footer = "Influx always syncs through iCloud, and that stays free. Influx Premium is optional."

    /// The price, in a build that sells it: the App Store's words for it,
    /// once they are in.
    private var priceRows: [Row] {
        sold ? [Row(topic: "Price", iCloud: "Free", cloud: cost ?? "Subscription")] : []
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(Self.pitch)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 20)
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 0) {
                        GridRow {
                            Text("")
                            Text("iCloud").fontWeight(.semibold)
                            Text("Influx Premium").fontWeight(.semibold)
                        }
                        .font(.subheadline)
                        .padding(.bottom, 10)
                        ForEach(Self.rows + priceRows) { row in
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
            .navigationTitle(SyncServiceSection.title)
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
