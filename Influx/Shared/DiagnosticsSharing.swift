// Diagnostics from the maintainer's own test installs (ADR 0044): a
// device paired with the diagnostics token sends its row events, sync
// journal and refresh log to the OAuth Worker, where an agent looks a post
// up by its address or author instead of asking for Row Details to be
// copied. Only a test install of Influx Preview can pair, and only one
// holding the token sends; nothing is sent without it. The release app never
// does, not even from TestFlight: App Review's own copy is a test install
// too, and its tools are not for a reviewer or a public tester.
//
// A test install asks the Worker for the token by its iCloud account, as a
// digest that names no one, and receives it once the key holder approves
// that account (`scripts/diagnostics.mjs approve`), so no one pastes a
// token. Stop Sharing declines on every device of the account until Share
// Diagnostics is pressed again; pasting a token still works where an
// install has no iCloud container.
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
    /// Set by Stop Sharing, in iCloud Keychain, so no device of the account
    /// asks for the token again until Share Diagnostics is pressed.
    nonisolated static let declinedAccount = "diagnostics-declined"
    /// How long a waiting install waits before asking again, doubling from
    /// the first to the last. Each ask costs an assertion, as an upload does.
    static let firstClaimRetry: Duration = .seconds(5 * 60)
    static let claimRetryLimit: Duration = .seconds(60 * 60)

    /// Whether this install may pair: a test install of an app that
    /// reports, once the App Store has said so.
    private(set) var isAvailable = false
    /// Whether this install holds a pairing token.
    private(set) var isPaired = false
    /// How the last upload ended.
    private(set) var status: DiagnosticsUploader.Status = .notYet
    private(set) var sent = 0
    /// Whether this install has asked for the token by its iCloud account
    /// and waits for the key holder to approve it.
    private(set) var isWaiting = false
    /// Whether this install can ask for the token by its iCloud account,
    /// rather than have one pasted in.
    var canClaim: Bool { Sync.containerID != nil }

    @ObservationIgnored private var store: InfluxStore?
    @ObservationIgnored private var uploader: DiagnosticsUploader?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var claimer: DiagnosticsClaim?
    @ObservationIgnored private var claimLoop: Task<Void, Never>?
    @ObservationIgnored private var claiming = false
    @ObservationIgnored private var lastClaim: ContinuousClock.Instant?

    #if canImport(Security)
    @ObservationIgnored private let keys: any CredentialStore = KeychainCredentialStore(
        service: "dev.bespokebits.influx.diagnostics", synchronizes: Sync.containerID != nil
    )
    #else
    @ObservationIgnored private let keys: any CredentialStore = InMemoryCredentialStore()
    #endif

    /// Whether the app with this bundle ID shares diagnostics at all: only
    /// Influx Preview, whose one tester is the maintainer.
    nonisolated static func isOffered(bundleID: String?) -> Bool {
        bundleID == "dev.bespokebits.influx.preview"
    }

    /// Called once the App Store confirms a test install. Starts sending
    /// if this device is paired.
    func start(store: InfluxStore) {
        guard Self.isOffered(bundleID: Bundle.main.bundleIdentifier) else {
            // What a release install paired by an earlier build logged.
            Task { await store.clearRefreshLog() }
            return
        }
        guard self.store == nil, let file = try? FieldPerformance.supportFile("Diagnostics.json"), let device = Self.device() else { return }
        self.store = store
        let keys = keys
        let account = Self.tokenAccount
        uploader = DiagnosticsUploader(
            store: store, attestation: .app,
            token: { (try? keys.data(for: account)).flatMap { String(data: $0, encoding: .utf8) } },
            device: device, file: file
        )
        claimer = DiagnosticsClaim(attestation: .app)
        isAvailable = true
        isPaired = token != nil
        if isPaired {
            begin()
        } else {
            // Stopped on another device while this one was closed.
            Task { await store.clearRefreshLog() }
            keepClaiming()
        }
    }

    /// Starts sending if the token has arrived since `start`: pairing on
    /// another device, or iCloud Keychain finishing late. Called as the app
    /// comes on screen.
    /// Otherwise asks for it by account, if this install isn't already.
    func checkPairing() {
        guard isAvailable, !isPaired else { return }
        guard token != nil else {
            // Coming on screen asks at once, not at the waiting loop's
            // next turn, which can be an hour off, so an account approved
            // meanwhile pairs now. Not more than once a minute.
            if claimLoop != nil, lastClaim.map({ ContinuousClock.now - $0 > .seconds(60) }) ?? true {
                Task { await claim() }
            }
            keepClaiming()
            return
        }
        isPaired = true
        isWaiting = false
        status = .notYet
        begin()
    }

    /// Share Diagnostics: undoes Stop Sharing and asks for the token now.
    func share() {
        try? keys.deleteData(for: Self.declinedAccount)
        claimLoop?.cancel()
        claimLoop = nil
        keepClaiming()
    }

    /// Pairs this device with a token from `scripts/diagnostics.mjs pair`.
    /// False when the text isn't a token.
    func pair(with text: String) -> Bool {
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DiagnosticsUploader.isWellFormed(token), (try? keys.setData(Data(token.utf8), for: Self.tokenAccount)) != nil else {
            return false
        }
        try? keys.deleteData(for: Self.declinedAccount)
        isPaired = true
        isWaiting = false
        begin()
        return true
    }

    /// Stops sending and forgets the token and the refresh log, and stops
    /// every device of the account asking for the token again. Declined
    /// before the token goes, so a device that sees the token gone sees
    /// the refusal too.
    func unpair() {
        try? keys.setData(Data("1".utf8), for: Self.declinedAccount)
        claimLoop?.cancel()
        claimLoop = nil
        isWaiting = false
        try? keys.deleteData(for: Self.tokenAccount)
        stop()
    }

    private var isDeclined: Bool {
        (try? keys.data(for: Self.declinedAccount)) != nil
    }

    /// Asks for the token by account until it comes, less often each time,
    /// unless this install is paired, Stop Sharing declined, or the build
    /// has no iCloud container to name the account by.
    private func keepClaiming() {
        guard claimLoop == nil, isAvailable, !isPaired, !isDeclined, canClaim else { return }
        claimLoop = Task {
            var wait = Self.firstClaimRetry
            while !Task.isCancelled, !isPaired, !isDeclined {
                await claim()
                guard !isPaired else { break }
                try? await Task.sleep(for: wait)
                wait = min(wait * 2, Self.claimRetryLimit)
            }
            if !Task.isCancelled { claimLoop = nil }
        }
    }

    /// Asks once. A token unlike the one held, as after the key holder
    /// approves again and retires the last, replaces it.
    private func claim() async {
        guard !claiming, !isDeclined, let claimer, let uploader, let device = Self.device(), let container = Sync.containerID else { return }
        claiming = true
        lastClaim = .now
        defer { claiming = false }
        guard let name = await Sync.accountRecordName(container: container) else { return }
        let account = DiagnosticsClaim.account(forRecordName: name)
        switch await claimer.claim(account: account, install: await uploader.install, device: device) {
        case let .token(new):
            isWaiting = false
            guard new != token, !isDeclined, (try? keys.setData(Data(new.utf8), for: Self.tokenAccount)) != nil else { return }
            isPaired = true
            status = .notYet
            begin()
        case .waiting:
            isWaiting = !isPaired
        case .off, .failed:
            break
        }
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
        // The Worker no longer takes this token: approved again, which
        // retired it. Ask for the new one, which the next run sends with.
        if status == .notPaired, token != nil { await claim() }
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
}
