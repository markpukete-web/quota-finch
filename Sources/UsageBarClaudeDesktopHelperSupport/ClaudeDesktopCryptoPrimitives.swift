import Foundation
import CommonCrypto
import CryptoKit

// MARK: - Fixed Error Enum (No variable bytes / raw errors)

public enum DiagnosticCryptoError: Error, Equatable, CustomStringConvertible, Sendable {
    case invalidKeyLength
    case blobSizeExceeded
    case unsupportedPrefix
    case truncatedCiphertext
    case decryptionFailed
    case malformedPadding
    case truncatedPlaintext
    case hostBindingMismatch

    public var description: String {
        switch self {
        case .invalidKeyLength: return "Invalid key length (must be 16 bytes)"
        case .blobSizeExceeded: return "Blob size exceeds 64 KiB bound"
        case .unsupportedPrefix: return "Unsupported encryption prefix"
        case .truncatedCiphertext: return "Ciphertext is empty or not block-aligned"
        case .decryptionFailed: return "AES-128-CBC decryption failed"
        case .malformedPadding: return "PKCS#7 padding is corrupted or invalid"
        case .truncatedPlaintext: return "Plaintext is below minimum 32-byte host binding header"
        case .hostBindingMismatch: return "Host binding SHA-256 header does not match target host key"
        }
    }
}

public typealias DiagnosticError = DiagnosticCryptoError

// MARK: - Core Decryption & Host-Binding Primitives

public func deriveAES128Key(password: String) -> Data? {
    let salt = "saltysalt"
    var keyData = Data(count: 16)
    let status = keyData.withUnsafeMutableBytes { keyPtr in
        CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
            salt, salt.utf8.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
            1003, keyPtr.bindMemory(to: UInt8.self).baseAddress, 16
        )
    }
    return status == kCCSuccess ? keyData : nil
}

public func decryptCandidate(encryptedBlob: Data, hostKey: String, key: Data) throws -> Data {
    // 1. Key validation guard: exactly 16 bytes (AES-128)
    guard key.count == 16 else { throw DiagnosticCryptoError.invalidKeyLength }

    // 2. Blob size bound (max 64 KiB)
    guard encryptedBlob.count <= 65536 else { throw DiagnosticCryptoError.blobSizeExceeded }

    // 3. Prefix check (exact 3-byte "v10": 0x76, 0x31, 0x30)
    guard encryptedBlob.count >= 3, encryptedBlob.prefix(3) == Data([0x76, 0x31, 0x30]) else {
        throw DiagnosticCryptoError.unsupportedPrefix
    }

    let ciphertext = encryptedBlob.dropFirst(3)
    guard !ciphertext.isEmpty, ciphertext.count % 16 == 0 else {
        throw DiagnosticCryptoError.truncatedCiphertext
    }

    let iv = Data(repeating: 0x20, count: 16)
    var decryptedBytes = Data(count: ciphertext.count)
    var numBytesDecrypted: size_t = 0

    let status = key.withUnsafeBytes { keyBytes in
        iv.withUnsafeBytes { ivBytes in
            ciphertext.withUnsafeBytes { cipherBytes in
                decryptedBytes.withUnsafeMutableBytes { plainBytes in
                    CCCrypt(
                        CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                        keyBytes.baseAddress, 16, ivBytes.baseAddress,
                        cipherBytes.baseAddress, ciphertext.count,
                        plainBytes.baseAddress, plainBytes.count, &numBytesDecrypted
                    )
                }
            }
        }
    }
    guard status == kCCSuccess else { throw DiagnosticCryptoError.decryptionFailed }

    // 4. Explicit PKCS#7 padding validation (do not rely on CommonCrypto's lenient padding handling)
    guard let padLen = decryptedBytes.last.map(Int.init), padLen >= 1, padLen <= 16, padLen <= decryptedBytes.count else {
        throw DiagnosticCryptoError.malformedPadding
    }
    let padStart = decryptedBytes.count - padLen
    for byte in decryptedBytes[padStart..<decryptedBytes.count] where Int(byte) != padLen {
        throw DiagnosticCryptoError.malformedPadding
    }

    let plaintext = decryptedBytes.prefix(padStart)
    guard plaintext.count <= 65536 else { throw DiagnosticCryptoError.blobSizeExceeded }
    guard plaintext.count >= 32 else { throw DiagnosticCryptoError.truncatedPlaintext }

    // 5. Host-binding SHA-256 header check
    let expectedHostHash = Data(SHA256.hash(data: Data(hostKey.utf8)))
    let actualHostHash = plaintext.prefix(32)
    guard actualHostHash == expectedHostHash else {
        throw DiagnosticCryptoError.hostBindingMismatch
    }

    return Data(plaintext.dropFirst(32))
}
