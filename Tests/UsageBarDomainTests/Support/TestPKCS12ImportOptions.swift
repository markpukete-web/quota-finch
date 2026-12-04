import Foundation
import Security
import XCTest

/// Returns options for `SecPKCS12Import` that ensure items are kept in process memory only
/// and never written to the user's default keychain on macOS.
///
/// On macOS, `SecPKCS12Import` defaults to writing imported keys and certificates to the default
/// keychain (`SecImportExport.h:704-712`). Starting with macOS 15.0, `kSecImportToMemoryOnly`
/// forces in-memory import. On macOS < 15.0, tests skip via `XCTSkip` to prevent persistent
/// keychain pollution.
func memoryOnlyPKCS12ImportOptions(passphrase: String) throws -> [String: Any] {
    if #available(macOS 15.0, *) {
        return [
            kSecImportExportPassphrase as String: passphrase,
            kSecImportToMemoryOnly as String: true
        ]
    } else {
        throw XCTSkip("SecPKCS12Import memory-only import requires macOS 15.0+ to avoid writing to default keychain")
    }
}
