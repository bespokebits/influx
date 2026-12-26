import Foundation
import Observation
import os
import InfluxKit

/// Influx Sync in the app (ADR 0045): this device's session with the
/// server, signing in with Apple and out again, deleting the reader's data
/// there, the feeds it checks, the reader's places
/// carried through it beside iCloud (ADR 0053), and its change stream.
///
/// It exists only when the build names a server (`InfluxSyncServer` in
/// Info.plist, from the `INFLUX_SYNC_SERVER` build setting, empty in every
/// committed file). Without one there is no session and no
/// stream, and every pass fetches its feeds itself, as before.
///
/// The session lives in this device's keychain only, in a service of this
/// app's own (`SyncServiceSessionStore`): never in iCloud Keychain, never
/// in CloudKit, never in a log. Influx and Influx Preview each sign in for
/// themselves. The key places are sealed with is the reader's, in iCloud
/// Keychain, so every device of the reader, in either app, has the same.
@MainActor
@Observable
final class SyncService {
    /// Whether this device holds a session; nil until the keychain is read.
    private(set) var isSignedIn: Bool?
    /// Preview waits for its stored choice before starting any service work.
    var previewsPremium: Bool { store.previewsPremium }
    private(set) var enabled: Bool
    private(set) var choiceLoaded: Bool
    private(set) var refused = false
    private(set) var choiceError: String?
    private let requiresPurchase: Bool
    /// What is under way now, if anything.
    private(set) var working: Work? {
        didSet { updateAutomaticSignIn() }
    }
    /// What the last action has to say, until the next one starts.
    private(set) var notice: String?
    /// Sign in with Apple failed while deleting: the screen offers to
    /// delete without it.
    var offersDeleteWithoutApple = false
    /// What this device knows of the reader's subscription (ADR 0051).
    private(set) var subscription = SyncSubscriptionStatus()

    enum Work: Equatable {
        case signingIn, signingOut, deleting, switching, subscribing, restoring
    }

    /// The subscription as this build sells it: the product, and the terms
    /// of use and privacy policy Subscribe needs beside it.
    struct Selling: Sendable {
        var productID: String
        var store: any AppStoreSubscriptions
        var terms: URL?
        var privacy: URL?
        /// Keeps that a purchase waits for approval (Ask to Buy) across
        /// launches; the app keeps it in its defaults.
        var pendingApproval = PendingApproval.inMemory()
        /// Opens the system's sheet for managing subscriptions.
        var manage: @Sendable (String) async -> Void
    }

    /// The defaults key that says a purchase made here waits for approval.
    nonisolated static let pendingApprovalKey = "InfluxSyncPurchaseAwaitingApproval"

    /// When a purchase was sent for approval, kept in the app's defaults:
    /// the approval can come after the app quit.
    nonisolated static let pendingApprovalInDefaults = PendingApproval(
        read: { UserDefaults.standard.object(forKey: pendingApprovalKey) as? Date },
        write: { date in
            if let date { UserDefaults.standard.set(date, forKey: pendingApprovalKey) } else { UserDefaults.standard.removeObject(forKey: pendingApprovalKey) }
        })

    @ObservationIgnored let sessions: SyncServiceSessionStore
    @ObservationIgnored let client: SyncServiceClient
    /// The reader's feeds read from the server, for each refresh pass
    /// (`Feeds`) and the change stream.
    @ObservationIgnored let feeds: SyncServiceFeeds
    /// The reader's places through the server, beside iCloud: while this
    /// device holds a session and the server serves the reader.
    @ObservationIgnored let places: SyncServicePlaces
    @ObservationIgnored let account: SyncServiceSignIn
    /// The subscription, in a build that names a product; nil otherwise,
    /// and then nothing of it shows or runs.
    @ObservationIgnored let purchases: SyncServicePurchases?
    @ObservationIgnored let selling: Selling?
    /// The server began serving the reader's feeds again: the app reads
    /// them now rather than at the next pass.
    @ObservationIgnored var servedAgain: (@MainActor () -> Void)?
    @ObservationIgnored private let store: InfluxStore
    /// How the change stream connects; nil where there is none (the stand-in
    /// server of UI tests).
    @ObservationIgnored private let transport: (any EventStreamTransport)?
    @ObservationIgnored private var choiceWatcher: Task<Void, Never>?
    @ObservationIgnored private var watchers: [Task<Void, Never>] = []
    @ObservationIgnored private var onScreen = false
    @ObservationIgnored private var automaticSignIn: Task<Void, Never>?
    @ObservationIgnored private let authorized: @Sendable (String) async -> Bool
    @ObservationIgnored private var stream: Task<Void, Never>?
    /// The server offered no stream: it isn't asked again until the app
    /// next comes on screen or signs in.
    @ObservationIgnored private var streamUnavailable = false

    private static let log = Logger(subsystem: "dev.bespokebits.influx", category: "SyncService")

    init(server: URL, store: InfluxStore, credentials: any CredentialStore, placeKeys: SyncServicePlaceKeys, http: any HTTPClient,
         apple: any AppleIDSignIn, transport: (any EventStreamTransport)?, selling: Selling? = nil,
         invitations: (any CredentialStore)? = nil, bundleID: String? = Bundle.main.bundleIdentifier,
         authorized: @escaping @Sendable (String) async -> Bool = { _ in false }) {
        let requiresPurchase = bundleID == "dev.bespokebits.influx"
        self.requiresPurchase = requiresPurchase
        enabled = !store.previewsPremium
        choiceLoaded = !store.previewsPremium
        self.authorized = authorized
        self.store = store
        self.transport = transport
        self.selling = selling
        sessions = SyncServiceSessionStore(server: server, credentials: credentials, invitations: invitations)
        client = SyncServiceClient(server: server, sessions: sessions, http: http, previewStore: store.previewsPremium ? store : nil)
        let access = SyncServiceSubscription(client: client, requiresPurchase: requiresPurchase)
        let feeds = SyncServiceFeeds(store: store, client: client, subscription: access)
        self.feeds = feeds
        // One record of the subscription for both: places go where feeds do.
        places = SyncServicePlaces(store: store, client: client, keys: placeKeys, subscription: feeds.subscription)
        account = SyncServiceSignIn(client: client, sessions: sessions, apple: apple)
        // The feeds' own record of the subscription, so a purchase the server
        // takes lets them be served at once.
        purchases = selling.map {
            SyncServicePurchases(productID: $0.productID, subscription: feeds.subscription, store: $0.store,
                                 pendingApproval: $0.pendingApproval)
        }
    }

    // MARK: The build's server

    /// The Info.plist key that names the server, from `INFLUX_SYNC_SERVER`.
    static let serverInfoKey = "InfluxSyncServer"

    /// The server `value` names, as an https origin; nil when it is empty
    /// or isn't one.
    static func server(from value: Any?) -> URL? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return ServerAddress.origin(from: text)
    }

    /// The server this build names, or nil: then Influx Sync isn't there.
    static var configuredServer: URL? {
        return server(from: Bundle.main.object(forInfoDictionaryKey: serverInfoKey))
    }

    /// The Info.plist keys of the subscription's product and of the two
    /// pages Subscribe needs beside it, from `INFLUX_SYNC_PRODUCT`,
    /// `INFLUX_SYNC_TERMS` and `INFLUX_SYNC_PRIVACY`. Each is empty in every
    /// committed file.
    static let productInfoKey = "InfluxSyncProduct"
    static let termsInfoKey = "InfluxSyncTerms"
    static let privacyInfoKey = "InfluxSyncPrivacy"

    /// The product ID `value` names; nil when it is empty.
    static func product(from value: Any?) -> String? {
        (value as? String)?.nilIfBlank
    }

    /// The https page `value` names; nil when it is empty or isn't one.
    static func page(from value: Any?) -> URL? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let url = URL(string: text), url.scheme?.lowercased() == "https", url.host() != nil else { return nil }
        return url
    }

    /// The subscription's product this build names, or nil: then there is
    /// no subscription in the app, and nothing of StoreKit loads.
    static var configuredProduct: String? {
        product(from: Bundle.main.object(forInfoDictionaryKey: productInfoKey))
    }

    static var configuredTerms: URL? { page(from: Bundle.main.object(forInfoDictionaryKey: termsInfoKey)) }
    static var configuredPrivacy: URL? { page(from: Bundle.main.object(forInfoDictionaryKey: privacyInfoKey)) }

    #if canImport(Security)
    /// Where the app keeps the session: a keychain service of this app's
    /// own, which never syncs.
    static func keychain(bundleID: String? = Bundle.main.bundleIdentifier) -> KeychainCredentialStore {
        KeychainCredentialStore(service: "\(bundleID ?? "dev.bespokebits.influx").sync-service", synchronizes: false)
    }

    /// A separate service for invitations. Preview and the main app
    /// never sign one another in. A build without sync never opens it.
    static func invitations(bundleID: String? = Bundle.main.bundleIdentifier,
                            enabled: Bool = Sync.containerID != nil) -> KeychainCredentialStore? {
        guard enabled, let bundleID else { return nil }
        return KeychainCredentialStore(service: "\(bundleID).sync-invitations", synchronizes: true)
    }

    /// Where the key places are sealed with is kept: one service for both
    /// apps, in iCloud Keychain in a build that syncs, so each device of
    /// the reader finds the key the first one made (ADR 0053).
    static func placeKeys(synchronizes: Bool = Sync.containerID != nil) -> SyncServicePlaceKeys {
        SyncServicePlaceKeys(store: KeychainCredentialStore(service: placeKeyService, synchronizes: synchronizes), cipher: .system)
    }
    #endif

    /// The keychain service of the place key, the same in both apps.
    static let placeKeyService = "dev.bespokebits.influx.place-key"

    // MARK: Running

    /// The settings observer stays alive even while Premium is off.
    func start() {
        guard choiceWatcher == nil, watchers.isEmpty else { return }
        guard previewsPremium else { startService(); return }
        let store = store
        choiceWatcher = Task { [weak self] in
            do {
                for try await on in store.observePreviewPremium() {
                    guard let self else { return }
                    choiceLoaded = true
                    await applyPreviewChoice(on)
                }
            } catch {
                self?.choiceError = Self.couldNotSwitch
            }
        }
    }

    private func applyPreviewChoice(_ on: Bool) async {
        guard enabled != on else { return }
        enabled = on
        if on {
            streamUnavailable = false
            if watchers.isEmpty {
                startService()
            } else {
                updateAutomaticSignIn()
                updateStream()
                syncPlaces()
                if let purchases { Task { await purchases.start() } }
            }
            if isSignedIn == true { servedAgain?() }
        } else {
            updateAutomaticSignIn()
            updateStream()
            await purchases?.stop()
        }
    }

    private func startService() {
        let store = store, sessions = sessions
        if let purchases {
            watchers.append(Task { [weak self] in
                for await status in await purchases.changes() {
                    guard let self else { return }
                    let servedBefore = subscription.subscription.map { requiresPurchase ? $0.active : $0.serves } ?? false
                    subscription = status
                    if requiresPurchase { updateStream() }
                    guard enabled else { continue }
                    let served = status.subscription.map { requiresPurchase ? $0.active : $0.serves } ?? false
                    if !servedBefore, served {
                        servedAgain?()
                        cameIntoService()
                    }
                }
            })
            // Off the main actor: the first StoreKit call loads InfluxPurchases.
            Task.detached(priority: .utility) { await purchases.start() }
        }
        let access = feeds.subscription
        watchers.append(Task { [weak self] in
            for await refused in access.refusalChanges {
                guard let self else { return }
                self.refused = refused
                updateStream()
            }
        })
        // A place or marker saved here goes up at once, as iCloud's does.
        watchers.append(Task { [weak self] in
            do {
                for try await waiting in store.observePendingSyncServiceChanges() where waiting > 0 {
                    guard let self else { return }
                    syncPlaces()
                }
            } catch {}
        })
        watchers.append(Task { [weak self] in
            for await signedIn in await sessions.signedIn() {
                guard let self else { return }
                let before = isSignedIn
                isSignedIn = signedIn
                if before != signedIn { updateAutomaticSignIn() }
                updateStream()
                // Signed in, the places go through the server too; signed
                // out, the carrier forgets what it knew and iCloud alone
                // carries them.
                if before != signedIn {
                    signedIn ? syncPlaces() : stopPlaces()
                    if enabled, signedIn, !requiresPurchase { servedAgain?() }
                }
                // A sign-in reads the subscription and hands over a purchase
                // that waited for one; a sign-out forgets it.
                if enabled, before != nil, before != signedIn, let purchases = self.purchases {
                    Task { await purchases.refresh() }
                }
            }
        })
    }

    /// The server serves this reader now: a stream it refused before runs
    /// again, and the places waiting here go up (ADR 0053).
    private func cameIntoService() {
        streamUnavailable = false
        updateStream()
        syncPlaces()
    }

    /// The app came on screen or left it: the change stream runs only
    /// while it is on screen.
    func setOnScreen(_ onScreen: Bool) {
        if enabled, onScreen, !self.onScreen {
            streamUnavailable = false
            if let purchases { Task { await purchases.cameOnScreen() } }
        }
        if self.onScreen != onScreen {
            self.onScreen = onScreen
            updateAutomaticSignIn()
        }
        updateStream()
    }

    /// Keychain can arrive after the switch, without a notification.
    /// Retry only while visible, backing off to one check every five
    /// minutes. Explicit account actions cancel any outstanding request.
    private func updateAutomaticSignIn() {
        automaticSignIn?.cancel()
        automaticSignIn = nil
        guard onScreen, enabled, isSignedIn != nil, working == nil else { return }
        let sessions = sessions, client = client, store = store, authorized = authorized
        automaticSignIn = Task {
            var seconds = 10
            while !Task.isCancelled {
                guard await sessions.syncSignIn(client: client, store: store, authorized: authorized) else { return }
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                seconds = min(seconds * 2, 300)
            }
        }
    }

    private var wantsStream: Bool {
        transport != nil && onScreen && servesReader && !streamUnavailable
    }

    private func updateStream() {
        if wantsStream, stream == nil, let transport {
            let feeds = feeds, places = places
            let events = SyncServiceEventStream(
                client: client, transport: transport,
                read: { if (try? await feeds.isOn()) == true { _ = try? await feeds.read() } },
                readPlaces: { try? await places.sync() })
            stream = Task { [weak self] in
                let ending = await events.run()
                Self.log.info("change stream ended: \(String(describing: ending), privacy: .public)")
                guard let self, !Task.isCancelled else { return }
                stream = nil
                // A refused session is forgotten, which the session's
                // watcher hears; a server without a stream waits.
                if ending == .unavailable { streamUnavailable = true }
                updateStream()
            }
        } else if !wantsStream, let running = stream {
            running.cancel()
            stream = nil
        }
    }

    // MARK: Places

    /// A pass over the reader's places, when this device holds a session.
    /// One runs at a time; one asked for meanwhile runs after it.
    func syncPlaces() {
        guard enabled, isSignedIn == true else { return }
        let places = places
        Task { try? await places.sync() }
    }

    private func stopPlaces() {
        let places = places
        Task { try? await places.stop() }
    }

    /// A pass over the reader's places, returning once it has ended or
    /// `limit` has passed: for when the app is put away, and for the
    /// "Syncing in Progress" screen, which then has the newest place, from
    /// the first screen at launch on.
    func syncPlaces(within limit: Duration) async {
        // At launch the session isn't read yet (nil): the carrier reads it,
        // and ends at once without one.
        guard enabled, isSignedIn != false else { return }
        let places = places
        await Self.wait(for: Task { try? await places.sync() }, upTo: limit)
    }

    /// Waits for `task` to end, or `limit`, whichever comes first.
    nonisolated static func wait(for task: Task<Void, Never>, upTo limit: Duration) async {
        let once = ResumeOnce()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            once.set(continuation)
            Task { await task.value; once.resume() }
            Task { try? await Task.sleep(for: limit); once.resume() }
        }
    }

    // MARK: What the reader does

    /// Sign in with Apple, then to the server.
    func signIn() async {
        guard enabled, working == nil else { return }
        begin(.signingIn)
        defer { working = nil }
        do throws(SyncServiceSignInError) {
            try await account.signIn()
            streamUnavailable = false
        } catch {
            notice = Self.signInMessage(for: error)
        }
    }

    /// Signs this device out.
    func signOut() async {
        guard enabled, working == nil else { return }
        begin(.signingOut)
        defer { working = nil }
        let confirmed = await account.signOut()
        if !confirmed { notice = Self.signedOutOffline }
    }

    /// Deletes the reader's data on the server, after one more Sign in
    /// with Apple. When that fails for any reason but the reader closing
    /// it, `offersDeleteWithoutApple` is set.
    func delete() async {
        guard enabled, working == nil else { return }
        begin(.deleting)
        defer { working = nil }
        do throws(SyncServiceSignInError) {
            try await account.deleteReader()
            notice = Self.deleted
        } catch .appleFailed {
            offersDeleteWithoutApple = true
        } catch {
            notice = Self.deleteMessage(for: error)
        }
    }

    /// Deletes without a new Sign in with Apple result: the authorization
    /// at Apple then stays until the person removes it.
    func deleteWithoutApple() async {
        guard enabled, working == nil else { return }
        begin(.deleting)
        defer { working = nil }
        do throws(SyncServiceSignInError) {
            try await account.deleteReaderWithoutApple()
            notice = Self.deletedWithoutApple
        } catch {
            notice = Self.deleteMessage(for: error)
        }
    }

    /// Only a tap writes. The same observation applies local and remote edits.
    func setPreviewPremium(_ on: Bool) async {
        guard previewsPremium, choiceLoaded, working == nil else { return }
        begin(.switching)
        defer { working = nil }
        choiceError = nil
        do {
            try await store.setPreviewPremium(on)
        } catch {
            choiceError = Self.couldNotSwitch
        }
    }

    // MARK: The subscription

    /// Whether the build names both pages Subscribe needs beside it.
    var hasSubscriptionLinks: Bool { selling?.terms != nil && selling?.privacy != nil }

    /// What the section says of the subscription, or nil for nothing.
    var subscriptionPanel: SubscriptionPanel? {
        guard selling != nil, isSignedIn == true else { return nil }
        return SubscriptionPanel.make(subscription, links: hasSubscriptionLinks, device: Self.device) { Self.day($0) }
    }

    /// A subscription's date: "January 22", with the year when it is more
    /// than six months away.
    static func day(_ date: Date, from now: Date = Date()) -> String {
        let style = Date.FormatStyle.dateTime.month(.wide).day()
        return date.formatted(abs(date.timeIntervalSince(now)) > 183 * 86_400 ? style.year() : style)
    }

    /// The free trial and price, for someone not signed in yet, once the
    /// App Store has answered.
    var priceBeforeSigningIn: String? {
        selling != nil && isSignedIn == false ? SubscriptionPanel.cost(subscription) : nil
    }

    var servesReader: Bool {
        guard enabled, isSignedIn == true, !refused else { return false }
        if requiresPurchase { return subscription.subscription?.active == true }
        return subscription.subscription?.serves != false
    }

    /// The section came on screen: reads the subscription again, or the
    /// price for someone not signed in.
    func readSubscription() async {
        guard enabled else { return }
        await purchases?.refresh()
        if isSignedIn == false { await purchases?.readOffer() }
    }

    func subscribe() async {
        guard enabled, working == nil, let purchases else { return }
        begin(.subscribing)
        defer { working = nil }
        _ = await purchases.subscribe()
    }

    /// Restore Purchases.
    func restorePurchases() async {
        guard enabled, working == nil, let purchases else { return }
        begin(.restoring)
        defer { working = nil }
        await purchases.restore()
    }

    /// Manage Subscription: the system's sheet.
    func manageSubscription() async {
        guard let selling else { return }
        await selling.manage(selling.productID)
    }

    private func begin(_ work: Work) {
        working = work
        notice = nil
        offersDeleteWithoutApple = false
    }

    // MARK: What the screen says

    static let device = SammyInbox.device
    static let couldNotSwitch = "Influx couldn’t change the setting. Try again."
    static let signedOutOffline = "Signed out on this \(device). Influx Premium couldn’t be reached, so it ends the session itself after 180 days unused."
    static let deleted = "Your Influx Premium data is deleted, and every device is signed out."
    static let deletedWithoutApple = "Your Influx Premium data is deleted, and every device is signed out. Influx stays in the Sign in with Apple list of your Apple Account until you remove it there."

    static func signInMessage(for error: SyncServiceSignInError) -> String? {
        switch error {
        case .cancelled: nil
        case .appleFailed: "Sign in with Apple didn’t finish. Check that this \(device) is signed in to an Apple Account, then try again."
        case .notKept: "Influx couldn’t keep the sign-in on this \(device). Try again."
        case .server(let error): serverMessage(for: error, doing: "sign you in")
        }
    }

    static func deleteMessage(for error: SyncServiceSignInError) -> String? {
        switch error {
        case .cancelled: "Nothing was deleted."
        case .appleFailed, .notKept: "Nothing was deleted. Try again."
        case .server(.refused(status: 401, _)):
            "Influx Premium didn’t accept that Apple Account, so nothing was deleted. Use the Apple Account you signed in with."
        case .server(.signedOut): "This \(device) isn’t signed in to Influx Premium any more. Sign in, then delete."
        case .server(let error): serverMessage(for: error, doing: "delete your data") + " Nothing was deleted."
        }
    }

    private static func serverMessage(for error: SyncServiceError, doing action: String) -> String {
        switch error {
        case .offline:
            return "Couldn’t reach Influx Premium. Check your connection and try again."
        case .retryLater(let date?):
            return "Influx Premium can’t \(action) right now. Try again after \(date.formatted(date: .omitted, time: .shortened))."
        case .retryLater(nil):
            return "Influx Premium can’t \(action) right now. Try again in a few minutes."
        case .signedOut:
            return "Influx Premium didn’t accept that sign-in. Try again."
        case .refused, .serverError, .badResponse:
            return "Influx Premium couldn’t \(action). Try again later."
        }
    }
}

/// Resumes a continuation once, whichever of two tasks comes first.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var done = false

    func set(_ continuation: CheckedContinuation<Void, Never>) {
        lock.withLock { self.continuation = continuation }
    }

    func resume() {
        let resuming: CheckedContinuation<Void, Never>? = lock.withLock {
            guard !done else { return nil }
            done = true
            return continuation
        }
        resuming?.resume()
    }
}
