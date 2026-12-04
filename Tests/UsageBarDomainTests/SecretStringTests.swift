import XCTest
@testable import UsageBarDomain

final class SecretStringTests: XCTestCase {
    func testRevealReturnsTheValue() {
        XCTAssertEqual(SecretString("hunter2").reveal(), "hunter2")
    }

    /// Interpolation is how a token reaches a log by accident, so interpolation
    /// must not produce the token.
    func testInterpolationAndDescriptionAreRedacted() {
        let secret = SecretString("sk-ant-abcdef0123456789")
        XCTAssertEqual("\(secret)", "<redacted>")
        XCTAssertEqual(secret.description, "<redacted>")
        XCTAssertEqual(secret.debugDescription, "<redacted>")
        XCTAssertFalse(String(reflecting: secret).contains("sk-ant"))
    }

    /// The honest limit, asserted rather than glossed over. `dump` walks stored
    /// properties by reflection and prints the value regardless of
    /// CustomDebugStringConvertible — verified on this toolchain. SecretString
    /// prevents ACCIDENTAL interpolation and encoding; it does not make
    /// disclosure impossible, and nothing here may call dump on one.
    func testDumpStillRevealsTheValue() {
        var output = ""
        dump(SecretString("sk-ant-abcdef0123456789"), to: &output)
        XCTAssertTrue(output.contains("sk-ant"),
                      "if this fails the limit has changed — update the documentation to match")
    }

    func testFingerprintIsStableAndDistinguishing() {
        let a = CredentialFingerprint(of: SecretString("token-one"))
        let b = CredentialFingerprint(of: SecretString("token-one"))
        let c = CredentialFingerprint(of: SecretString("token-two"))
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, c)
    }

    func testFingerprintDoesNotPrintItsDigest() {
        XCTAssertEqual(CredentialFingerprint(of: SecretString("token-one")).description, "<fingerprint>")
    }
}
