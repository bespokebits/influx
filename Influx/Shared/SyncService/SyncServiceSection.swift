import SwiftUI
import InfluxKit

/// The current carrier and account details. PremiumRow also works without a service.
struct SyncSection: View {
    /// Nil in a build that names no server, where iCloud carries it all.
    let service: SyncService?

    var body: some View {
        Section {
            SectionLabel(title: "Sync")
                .labelRow()
            HStack {
                Text("Syncing through")
                Spacer()
                Text(service?.servesReader == true ? SyncServiceSection.title : "iCloud")
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("sync-service-carrier")
            .flatRow()
            if let service, service.enabled {
                SyncServiceSection(service: service)
            }
        }
        .flatSection()
    }
}

/// The price, account actions, subscription and deletion controls.
struct SyncServiceSection: View {
    @Bindable var service: SyncService
    @State private var confirmsDelete = false

    static let title = "Influx Premium"
    static let disclosure = "Influx Premium checks supported RSS feeds for all your devices. It can see which feeds you follow, their articles and when you check them."
    static let lead = "Sync without the wait"
    static let deleteTitle = "Delete your Influx Premium data?"
    static let deleteMessage = "This deletes everything Influx Premium keeps for you and signs out every device. Your feeds stay on your devices. You’ll sign in with Apple once more to confirm it’s you."
    static let appleFailedTitle = "Sign in with Apple didn’t finish"
    static let appleFailedMessage = "You can still delete your data. Influx then stays in the Sign in with Apple list of your Apple Account until you remove it there, in your Apple Account settings."

    @ViewBuilder var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(Self.lead)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("sync-service-lead")
            Text(Self.disclosure)
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let price = service.priceBeforeSigningIn {
                Text(price)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("sync-service-price")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 4)
        .listRowSeparator(.hidden)
        signInRow
            .listRowSeparator(.hidden)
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
                    .foregroundStyle(Color.paint(Broadsheet.alarm))
            }
            .buttonStyle(.borderless)
            .disabled(service.working != nil)
            .listRowSeparator(.hidden)
            .accessibilityIdentifier("sync-service-delete")
            .flatConfirmation(Self.deleteTitle, isPresented: $confirmsDelete, message: Self.deleteMessage,
                              confirm: "Delete", confirmID: "sync-service-delete-confirm") {
                Task { await service.delete() }
            }
        }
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
        .flatConfirmation(Self.appleFailedTitle, isPresented: $service.offersDeleteWithoutApple, message: Self.appleFailedMessage,
                          confirm: "Delete Without It", confirmID: "sync-service-delete-without-apple") {
            Task { await service.deleteWithoutApple() }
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
                    if offer.title != SyncServiceSection.title {
                        Text(offer.title)
                            .font(.callout.weight(.semibold))
                            .accessibilityIdentifier("sync-subscription-title")
                    }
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
                    .foregroundStyle(Color.paint(Broadsheet.ink))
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
