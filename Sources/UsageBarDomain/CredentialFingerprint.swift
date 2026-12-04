import CryptoKit
import Foundation

/// A non-secret, stable identity for a credential: SHA-256 of the token.
///
/// This is how the Claude reader answers "is the stored credential still the one
/// I used?" without holding two tokens, and without `mdat` — which changes when
/// any field in the shared blob changes and so reports that the *item* changed,
/// not that the *access token* did.
///
/// Never persisted, never logged, never shown; not `Codable` for that reason.
public struct CredentialFingerprint: Hashable, Sendable, CustomStringConvertible {
    private let digest: String

    public init(of secret: SecretString) {
        self.digest = SHA256.hash(data: Data(secret.reveal().utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    public var description: String { "<fingerprint>" }
}
