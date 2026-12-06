import Foundation
import Observation
import os
import InfluxKit

/// Influx Sync in the app (ADR 0045): this device's session with the
/// server, signing in with Apple and out again, deleting the reader's data
/// there, the switch that reads feeds through it, and its change stream.
///
/// It exists only when the build names a server (`InfluxSyncServer` in
/// Info.plist, from the `INFLUX_SYNC_SERVER` build setting, empty in every
/// committed file). Without one there is no section, no session and no
/// stream, and every pass fetches its feeds itself, as before.
///
/// The session lives in this device's keychain only, in a service of this
/// app's own (`SyncServiceSessionStore`): never in iCloud Keychain, never
/// in CloudKit, never in a log. Influx and Influx Preview each sign in for
/// themselves.
@MainActor
@Observable
final class SyncService {
    /// Whether this device holds a session; nil until the keychain is read.
    private(set) var isSignedIn: Bool?
    /// The reader's switch, the same on every device.
    private(set) var isOn = false
    /// What is under way now, if anything.
    private(set) var working: Work?
    /// What the last action has to say, until the next one starts.
    private(set) var notice: String?
    /// Sign in with Apple failed while deleting: the screen offers to
    /// delete without it.
    var offersDeleteWithoutApple = false

    enum Work: Equatable {
        case signingIn, signingOut, deleting, switching
    }

    /// The server's origin.
    @ObservationIgnored let server: URL
    @ObservationIgnored let sessions: SyncServiceSessionStore
    @ObservationIgnored let client: SyncServiceClient
    /// The reader's feeds read from the server, for each refresh pass
    /// (`Feeds`) and the change stream.
    @ObservationIgnored let feeds: SyncServiceFeeds
    @ObservationIgnored let account: SyncServiceSignIn
    @ObservationIgnored private let store: InfluxStore
    /// How the change stream connects; nil where there is none (the stand-in
    /// server of UI tests).
    @ObservationIgnored private let transport: (any EventStreamTransport)?
    @ObservationIgnored private var watchers: [Task<Void, Never>] = []
    @ObservationIgnored private var onScreen = false
    @ObservationIgnored private var stream: Task<Void, Never>?
    /// The server offered no stream: it isn't asked again until the app
    /// next comes on screen or signs in.
    @ObservationIgnored private var streamUnavailable = false

    private static let log = Logger(subsystem: "dev.bespokebits.influx", category: "SyncService")

    init(server: URL, store: InfluxStore, credentials: any CredentialStore, http: any HTTPClient,
         apple: any AppleIDSignIn, transport: (any EventStreamTransport)?) {
        self.server = server
        self.store = store
        self.transport = transport
        sessions = SyncServiceSessionStore(server: server, credentials: credentials)
        client = SyncServiceClient(server: server, sessions: sessions, http: http)
        feeds = SyncServiceFeeds(store: store, client: client)
        account = SyncServiceSignIn(client: client, sessions: sessions, store: store, apple: apple)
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
        server(from: Bundle.main.object(forInfoDictionaryKey: serverInfoKey))
    }

    #if canImport(Security)
    /// Where the app keeps the session: a keychain service of this app's
    /// own, which never syncs.
    static func keychain(bundleID: String? = Bundle.main.bundleIdentifier) -> KeychainCredentialStore {
        KeychainCredentialStore(service: "\(bundleID ?? "dev.bespokebits.influx").sync-service", synchronizes: false)
    }
    #endif

    // MARK: Running

    /// Watches the switch and the session, and runs the change stream while
    /// both are on and the app is on screen. Calling it again does nothing.
    func start() {
        guard watchers.isEmpty else { return }
        let store = store, sessions = sessions
        watchers.append(Task { [weak self] in
            do {
                for try await on in store.observeSyncServiceFeedsOn() {
                    guard let self else { return }
                    isOn = on
                    updateStream()
                }
            } catch {}
        })
        watchers.append(Task { [weak self] in
            for await signedIn in await sessions.signedIn() {
                guard let self else { return }
                isSignedIn = signedIn
                updateStream()
            }
        })
    }

    /// The app came on screen or left it: the change stream runs only
    /// while it is on screen.
    func setOnScreen(_ onScreen: Bool) {
        if onScreen, !self.onScreen { streamUnavailable = false }
        self.onScreen = onScreen
        updateStream()
    }

    private var wantsStream: Bool {
        transport != nil && onScreen && isOn && isSignedIn == true && !streamUnavailable
    }

    private func updateStream() {
        if wantsStream, stream == nil, let transport {
            let events = SyncServiceEventStream(feeds: feeds, transport: transport)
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

    /// Whether the change stream runs now, for tests.
    var isStreaming: Bool { stream != nil }

    // MARK: What the reader does

    /// Sign in with Apple, then to the server.
    func signIn() async {
        guard working == nil else { return }
        begin(.signingIn)
        defer { working = nil }
        do throws(SyncServiceSignInError) {
            try await account.signIn()
            streamUnavailable = false
        } catch {
            notice = Self.signInMessage(for: error)
        }
    }

    /// Signs this device out. The switch stays as it is: it belongs to
    /// every device.
    func signOut() async {
        guard working == nil else { return }
        begin(.signingOut)
        defer { working = nil }
        let confirmed = await account.signOut()
        if !confirmed { notice = Self.signedOutOffline }
    }

    /// Deletes the reader's data on the server, after one more Sign in
    /// with Apple. When that fails for any reason but the reader closing
    /// it, `offersDeleteWithoutApple` is set.
    func delete() async {
        guard working == nil else { return }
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
        guard working == nil else { return }
        begin(.deleting)
        defer { working = nil }
        do throws(SyncServiceSignInError) {
            try await account.deleteReaderWithoutApple()
            notice = Self.deletedWithoutApple
        } catch {
            notice = Self.deleteMessage(for: error)
        }
    }

    /// Turns the switch on or off for every device. On needs a session
    /// here.
    func setOn(_ on: Bool) async {
        guard working == nil else { return }
        begin(.switching)
        defer { working = nil }
        do {
            try await account.setFeeds(on: on)
            isOn = on
            updateStream()
        } catch SyncServiceError.signedOut {
            notice = Self.signInFirst
        } catch {
            notice = Self.couldNotSwitch
        }
    }

    private func begin(_ work: Work) {
        working = work
        notice = nil
        offersDeleteWithoutApple = false
    }

    // MARK: What the screen says

    static let device = SammyInbox.device
    static let signInFirst = "Sign in on this \(device) first."
    static let couldNotSwitch = "Influx couldn’t change the setting. Try again."
    static let signedOutOffline = "Signed out on this \(device). Influx Sync couldn’t be reached, so it ends the session itself after 180 days unused."
    static let deleted = "Your Influx Sync data is deleted, and every device is signed out."
    static let deletedWithoutApple = "Your Influx Sync data is deleted, and every device is signed out. Influx stays in the Sign in with Apple list of your Apple Account until you remove it there."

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
            "Influx Sync didn’t accept that Apple Account, so nothing was deleted. Use the Apple Account you signed in with."
        case .server(.signedOut): "This \(device) isn’t signed in to Influx Sync any more. Sign in, then delete."
        case .server(let error): (serverMessage(for: error, doing: "delete your data") ?? "") + " Nothing was deleted."
        }
    }

    private static func serverMessage(for error: SyncServiceError, doing action: String) -> String? {
        switch error {
        case .offline:
            return "Couldn’t reach Influx Sync. Check your connection and try again."
        case .retryLater(let date?):
            return "Influx Sync can’t \(action) right now. Try again after \(date.formatted(date: .omitted, time: .shortened))."
        case .retryLater(nil):
            return "Influx Sync can’t \(action) right now. Try again in a few minutes."
        case .signedOut:
            return "Influx Sync didn’t accept that sign-in. Try again."
        case .refused, .serverError, .badResponse:
            return "Influx Sync couldn’t \(action). Try again later."
        }
    }
}
