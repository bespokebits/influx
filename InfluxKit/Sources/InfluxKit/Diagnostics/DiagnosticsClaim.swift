import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Asks the OAuth Worker for the pairing token by iCloud account (ADR
/// 0044), so a test install pairs without anyone pasting a token into it.
///
/// The install names its iCloud account by a digest of the account's
/// record name, which names no person, and itself by its diagnostics ID,
/// app, device and build. The Worker answers "waiting" until the holder of
/// the diagnostics read key approves that account, and the token after,
/// to every install of that account that asks. Each request is attested
/// like an upload, so only the release and Preview apps can ask.
public struct DiagnosticsClaim: Sendable {
    /// Where claims go.
    public static let endpoint = URL(string: "https://influx.bespokebits.dev/diagnostics/claim")!

    /// What a claim came to.
    public enum Answer: Sendable, Equatable {
        /// The account is approved: the pairing token to keep.
        case token(String)
        /// Asked; the account isn't approved yet.
        case waiting
        /// The Worker takes no diagnostics now, or no more installs wait.
        case off
        /// The request failed or wasn't attested: ask again later.
        case failed(String)
    }

    private let attestation: CallerAttestation
    private let endpoint: URL

    public init(attestation: CallerAttestation, endpoint: URL = DiagnosticsClaim.endpoint) {
        self.attestation = attestation
        self.endpoint = endpoint
    }

    /// The account's name in the Worker's terms: the SHA-256 of a fixed
    /// prefix and the iCloud user record name, in lowercase hex. The same
    /// account gives the same digest on every device.
    public static func account(forRecordName recordName: String) -> String {
        RecordNameHash.hex(Array("influx-diagnostics:\(recordName)".utf8))
    }

    /// Asks once. `install` is the uploader's diagnostics ID.
    public func claim(account: String, install: String, device: DiagnosticsUploader.Device) async -> Answer {
        let claimant = Claimant(install: install, platform: device.platform.rawValue, build: device.build, os: device.os, device: device.device)
        do {
            let (data, response) = try await attestation.send(to: endpoint) { challenge in
                guard let challenge else { throw DiagnosticsUploader.NotAttested() }
                return try JSONEncoder().encode(Body(challenge: challenge, account: account, claimant: claimant))
            }
            switch response.statusCode {
            case 200:
                guard let token = (try? JSONDecoder().decode(Granted.self, from: data))?.token,
                      DiagnosticsUploader.isWellFormed(token) else { return .failed("malformed answer") }
                return .token(token)
            case 202:
                return .waiting
            case 503:
                return .off
            case 429:
                let code = (try? JSONDecoder().decode(Refusal.self, from: data))?.error
                return code == "too_many_waiting" ? .off : .failed("busy")
            default:
                let code = (try? JSONDecoder().decode(Refusal.self, from: data))?.error
                return .failed(code ?? "answered \(response.statusCode)")
            }
        } catch is DiagnosticsUploader.NotAttested {
            return .failed("not attested")
        } catch {
            return .failed("unreachable")
        }
    }

    private struct Claimant: Encodable, Sendable {
        var install: String
        var platform: String
        var build: String
        var os: String
        var device: String
    }

    private struct Body: Encodable, Sendable {
        var challenge: String
        var account: String
        var claimant: Claimant
    }

    private struct Granted: Decodable {
        var token: String
    }

    private struct Refusal: Decodable {
        var error: String?
    }
}
