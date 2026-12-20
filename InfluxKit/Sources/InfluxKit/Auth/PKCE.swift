import Foundation
import OAuthPKCE

/// A proof key for one authorization request (RFC 7636), S256 only. A new
/// one is made for every sign-in and never reused.
public struct PKCE: Sendable, Hashable, Codable {
    /// Sent with the token request.
    public let verifier: String
    /// Sent with the authorization request: base64url(SHA-256(verifier)).
    public let challenge: String
    public var method: String { "S256" }

    public init(crypto: OAuthCrypto) throws {
        let proof = try OAuthPKCE.PKCE(entropy: crypto.randomBytes(32), sha256: crypto.sha256)
        verifier = proof.verifier
        challenge = proof.challenge
    }

    init(verifier: String, crypto: OAuthCrypto) throws {
        let proof = try OAuthPKCE.PKCE(verifier: verifier, sha256: crypto.sha256)
        self.verifier = proof.verifier
        challenge = proof.challenge
    }
}
