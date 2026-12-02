// Diagnostics from the maintainer's own test installs (ADR 0044): a
// device paired with the diagnostics token sends its row events, sync
// journal and refresh log to the OAuth Worker, where an agent looks a post
// up by its address or author instead of asking for Row Details to be
// copied. Only a test install of the release or Preview app can pair, and
// only one holding the token sends; nothing is sent without it.
import CryptoKit
import Foundation
import InfluxKit
import Observation

@MainActor @Observable
final class DiagnosticsSharing {
    static let shared = DiagnosticsSharing()

    /// How often lines go while the app runs. Each upload costs an
    /// assertion from the App Attest key's daily allowance, which Bluesky
    /// shares, so not more often; and none when nothing new was logged.
    static let interval: Duration = .seconds(15 * 60)
    /// The pairing token's place in the keychain.
    nonisolated static let tokenAccount = "diagnostics-token"

    /// Whether this install may pair: a test install of an app that
    /// reports, once the App Store has said so.
    private(set) var isAvailable = false
    /// Whether this install holds a pairing token.
    private(set) var isPaired = false
    /// How the last upload ended.
    private(set) var status: DiagnosticsUploader.Status = .notYet
    private(set) var sent = 0

    @ObservationIgnored private var store: InfluxStore?
    @ObservationIgnored private var uploader: DiagnosticsUploader?
    @ObservationIgnored private var loop: Task<Void, Never>?

    #if canImport(Security)
    @ObservationIgnored private let keys: any CredentialStore = KeychainCredentialStore(
        service: "dev.bespokebits.influx.diagnostics", synchronizes: Sync.containerID != nil
    )
    #else
    @ObservationIgnored private let keys: any CredentialStore = InMemoryCredentialStore()
    #endif

    /// Called once the App Store confirms a test install. Starts sending
    /// if this device is paired.
    func start(store: InfluxStore) {
        guard self.store == nil, let file = try? Self.supportFile("Diagnostics.json"), let device = Self.device() else { return }
        self.store = store
        let keys = keys
        let account = Self.tokenAccount
        uploader = DiagnosticsUploader(
            store: store, attestation: .app,
            token: { (try? keys.data(for: account)).flatMap { String(data: $0, encoding: .utf8) } },
            device: device, file: file
        )
        isAvailable = true
        isPaired = token != nil
        if isPaired {
            begin()
        } else {
            // Stopped on another device while this one was closed.
            Task { await store.clearRefreshLog() }
        }
    }

    /// Starts sending if the token has arrived since `start`: pairing on
    /// another device, or iCloud Keychain finishing late. Called as the app
    /// comes on screen.
    func checkPairing() {
        guard isAvailable, !isPaired, token != nil else { return }
        isPaired = true
        status = .notYet
        begin()
    }

    /// Pairs this device with a token from `scripts/diagnostics.mjs pair`.
    /// False when the text isn't a token.
    func pair(with text: String) -> Bool {
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DiagnosticsUploader.isWellFormed(token), (try? keys.setData(Data(token.utf8), for: Self.tokenAccount)) != nil else {
            return false
        }
        isPaired = true
        begin()
        return true
    }

    /// Stops sending and forgets the token and the refresh log.
    func unpair() {
        try? keys.deleteData(for: Self.tokenAccount)
        stop()
    }

    /// Stops the uploads and the refresh log, as on every device once the
    /// token is gone from iCloud Keychain.
    private func stop() {
        isPaired = false
        loop?.cancel()
        loop = nil
        if let uploader { Task { await uploader.cancel() } }
        status = .notPaired
        guard let store else { return }
        store.keepsRefreshes = false
        Task { await store.clearRefreshLog() }
    }

    /// Sends what is new, as the app leaves the screen. A send the phone
    /// suspends part way loses nothing: the lines go with the next one.
    func send() {
        Task { await flush() }
    }

    /// Sends what is new and waits for it: the Mac's quit, which gives
    /// leaving a moment (TerminationDelegate) and ends the app after it.
    func flush() async {
        guard isPaired, let uploader else { return }
        await upload(uploader)
    }

    private var token: String? {
        (try? keys.data(for: Self.tokenAccount)).flatMap { String(data: $0, encoding: .utf8) }
    }

    private func begin() {
        store?.keepsRefreshes = true
        guard loop == nil, let uploader else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.upload(uploader)
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    private func upload(_ uploader: DiagnosticsUploader) async {
        await forgetIfTokenChanged()
        await uploader.upload()
        status = await uploader.status
        sent = await uploader.sentThisRun
        // Stop Sharing on another device removed the token from iCloud
        // Keychain: stop here too, rather than keep logging refreshes that a
        // later token would send.
        if status == .notPaired, token == nil { stop() }
    }

    /// Stop Sharing and a new pairing on another device can both reach
    /// this one between two of its runs, so it never sees the token gone.
    /// A token unlike the last one sent with means the same as that: the
    /// refresh log logged under the old one is deleted, not sent.
    private func forgetIfTokenChanged() async {
        guard let token, let store else { return }
        let seen = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        let defaults = UserDefaults.standard
        if let previous = defaults.string(forKey: Self.tokenSeenKey), previous != seen {
            await store.clearRefreshLog()
        }
        defaults.set(seen, forKey: Self.tokenSeenKey)
    }

    /// A digest of the token this device last sent with, never the token.
    private static let tokenSeenKey = "DiagnosticsTokenSeen"

    /// This device in the Worker's terms.
    private static func device() -> DiagnosticsUploader.Device? {
        #if os(iOS)
        let platform = CallerAttestation.Platform.ios
        #else
        let platform = CallerAttestation.Platform.mac
        #endif
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return DiagnosticsUploader.Device(
            platform: platform, build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
            os: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)", device: hardwareModel()
        )
    }

    /// The hardware model, such as "iPhone16,2" or "Mac15,6".
    private static func hardwareModel() -> String {
        #if os(iOS)
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        #else
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [UInt8](repeating: 0, count: size)
        sysctlbyname("hw.model", &model, &size, nil, 0)
        return String(decoding: model.prefix { $0 != 0 }, as: UTF8.self)
        #endif
    }

    /// Application Support/<bundle ID>/<name>, beside the library.
    private static func supportFile(_ name: String) throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return support.appending(path: FieldPerformance.releaseBundleID, directoryHint: .isDirectory)
            .appending(path: name)
    }
}
