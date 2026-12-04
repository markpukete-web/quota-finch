import Foundation
import CommonCrypto
import CryptoKit
import XCTest
@testable import UsageBarClaudeDesktopHelperSupport

final class ClaudeDesktopCryptoTests: XCTestCase {
    private func encryptTestCandidate(payload: Data, hostKey: String, key: Data) -> Data {
        let hostHash = Data(SHA256.hash(data: Data(hostKey.utf8)))
        var plaintext = hostHash
        plaintext.append(payload)

        // PKCS#7 padding
        let padLen = 16 - (plaintext.count % 16)
        plaintext.append(contentsOf: repeatElement(UInt8(padLen), count: padLen))

        let iv = Data(repeating: 0x20, count: 16)
        var ciphertext = Data(count: plaintext.count)
        var numBytesEncrypted: size_t = 0

        _ = key.withUnsafeBytes { keyBytes in
            iv.withUnsafeBytes { ivBytes in
                plaintext.withUnsafeBytes { plainBytes in
                    ciphertext.withUnsafeMutableBytes { cipherBytes in
                        CCCrypt(
                            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                            keyBytes.baseAddress, 16, ivBytes.baseAddress,
                            plainBytes.baseAddress, plaintext.count,
                            cipherBytes.baseAddress, cipherBytes.count, &numBytesEncrypted
                        )
                    }
                }
            }
        }

        var blob = Data([0x76, 0x31, 0x30]) // "v10"
        blob.append(ciphertext)
        return blob
    }

    func testDeriveAES128Key() {
        let key1 = deriveAES128Key(password: "test-passphrase")
        XCTAssertNotNil(key1)
        XCTAssertEqual(key1?.count, 16)

        let key2 = deriveAES128Key(password: "test-passphrase")
        XCTAssertEqual(key1, key2)

        let emptyKey = deriveAES128Key(password: "")
        XCTAssertNotNil(emptyKey)
        XCTAssertEqual(emptyKey?.count, 16)
    }

    func testDecryptCandidateSuccess() throws {
        let password = "dummy-password"
        guard let key = deriveAES128Key(password: password) else {
            return XCTFail("Key derivation failed")
        }
        let hostKey = "claude.ai"
        let secret = Data("sk-ant-test-session-token-12345".utf8)
        let encrypted = encryptTestCandidate(payload: secret, hostKey: hostKey, key: key)

        let decrypted = try decryptCandidate(encryptedBlob: encrypted, hostKey: hostKey, key: key)
        XCTAssertEqual(decrypted, secret)
    }

    func testDecryptCandidateKeyValidation() {
        let invalidKey = Data(repeating: 0x42, count: 15)
        XCTAssertThrowsError(try decryptCandidate(encryptedBlob: Data([0x76, 0x31, 0x30]), hostKey: "claude.ai", key: invalidKey)) { error in
            XCTAssertEqual(error as? DiagnosticCryptoError, .invalidKeyLength)
        }
    }

    func testDecryptCandidateBlobSizeExceeded() {
        let key = Data(repeating: 0x42, count: 16)
        let oversizedBlob = Data(repeating: 0x01, count: 65537)
        XCTAssertThrowsError(try decryptCandidate(encryptedBlob: oversizedBlob, hostKey: "claude.ai", key: key)) { error in
            XCTAssertEqual(error as? DiagnosticCryptoError, .blobSizeExceeded)
        }
    }

    func testDecryptCandidateUnsupportedPrefix() {
        let key = Data(repeating: 0x42, count: 16)
        let wrongPrefix = Data([0x76, 0x32, 0x30]) + Data(repeating: 0xAA, count: 32)
        XCTAssertThrowsError(try decryptCandidate(encryptedBlob: wrongPrefix, hostKey: "claude.ai", key: key)) { error in
            XCTAssertEqual(error as? DiagnosticCryptoError, .unsupportedPrefix)
        }

        let shortBlob = Data([0x76, 0x31])
        XCTAssertThrowsError(try decryptCandidate(encryptedBlob: shortBlob, hostKey: "claude.ai", key: key)) { error in
            XCTAssertEqual(error as? DiagnosticCryptoError, .unsupportedPrefix)
        }
    }

    func testDecryptCandidateTruncatedCiphertext() {
        let key = Data(repeating: 0x42, count: 16)
        // empty ciphertext after v10
        let emptyCipher = Data([0x76, 0x31, 0x30])
        XCTAssertThrowsError(try decryptCandidate(encryptedBlob: emptyCipher, hostKey: "claude.ai", key: key)) { error in
            XCTAssertEqual(error as? DiagnosticCryptoError, .truncatedCiphertext)
        }

        // not 16-byte aligned
        let unaligned = Data([0x76, 0x31, 0x30]) + Data(repeating: 0xAA, count: 17)
        XCTAssertThrowsError(try decryptCandidate(encryptedBlob: unaligned, hostKey: "claude.ai", key: key)) { error in
            XCTAssertEqual(error as? DiagnosticCryptoError, .truncatedCiphertext)
        }
    }

    func testDecryptCandidateHostBindingMismatch() throws {
        guard let key = deriveAES128Key(password: "test-pass") else { return XCTFail() }
        let payload = Data("payload".utf8)
        let encrypted = encryptTestCandidate(payload: payload, hostKey: "claude.ai", key: key)

        XCTAssertThrowsError(try decryptCandidate(encryptedBlob: encrypted, hostKey: ".claude.ai", key: key)) { error in
            XCTAssertEqual(error as? DiagnosticCryptoError, .hostBindingMismatch)
        }
    }

    func testDecryptCandidateMalformedPadding() throws {
        guard let key = deriveAES128Key(password: "test-synthetic-claude-password") else { return XCTFail() }
        let badPadHex = "763130fce2523d9ec1b7cbc9ec7c5435f0f71738f697629247741c86980b512fc23da7fd98b250b1ce4e6be63ff174f0a0a6ca"
        var data = Data()
        var index = badPadHex.startIndex
        while index < badPadHex.endIndex {
            let nextIndex = badPadHex.index(index, offsetBy: 2)
            if let byte = UInt8(badPadHex[index..<nextIndex], radix: 16) { data.append(byte) }
            index = nextIndex
        }
        XCTAssertThrowsError(try decryptCandidate(encryptedBlob: data, hostKey: ".claude.ai", key: key)) { error in
            XCTAssertEqual(error as? DiagnosticCryptoError, .malformedPadding)
        }
    }
}
