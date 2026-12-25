import Foundation
import Testing
@testable import InfluxKit

@Suite struct SharedAuth {
    @Test func pkceChallengeIsTheHashedVerifier() throws {
        let crypto = OAuthCrypto.fake()
        let pkce = try PKCE(crypto: crypto)
        // 32 random bytes make a 43-character verifier, the shortest allowed.
        #expect(pkce.verifier.count == 43)
        #expect(pkce.challenge == crypto.sha256(Data(pkce.verifier.utf8)).base64URLEncoded)
        #expect(pkce.method == "S256")
        #expect(try PKCE(crypto: crypto).verifier != pkce.verifier)
    }

    @Test func pkceRequiresValidEntropyAndDigest() {
        var crypto = OAuthCrypto.fake()
        crypto.randomBytes = { _ in Data(count: 31) }
        #expect(throws: (any Error).self) { try PKCE(crypto: crypto) }
        crypto = OAuthCrypto.fake()
        crypto.sha256 = { _ in Data(count: 31) }
        #expect(throws: (any Error).self) { try PKCE(crypto: crypto) }
    }

    #if canImport(CryptoKit)
    #endif
}
