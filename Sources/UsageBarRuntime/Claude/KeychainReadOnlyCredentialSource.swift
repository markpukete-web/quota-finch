import Darwin
import Foundation
import Security
import UsageBarDomain

public typealias KeychainQueryFunction = @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
public typealias UserInteractionSetter = @Sendable (Bool) -> Void

public final class KeychainReadOnlyCredentialSource: ReadOnlyCredentialSource, Sendable {
    private static let authenticationUIFailValue: String = {
        // scratch/keychain-repair-brief.md records why the modern LAContext key is inapplicable:
        // this item uses a legacy trusted-application ACL, not kSecAttrAccessControl. Keep the
        // deprecated kSecUseAuthenticationUIFail exception scoped to this one runtime lookup.
        let securityPath = "/System/Library/Frameworks/Security.framework/Security"
        guard let handle = dlopen(securityPath, RTLD_NOW) else {
            return "u_AuthUIF"
        }
        defer { dlclose(handle) }

        guard let symbol = dlsym(handle, "kSecUseAuthenticationUIFail") else {
            return "u_AuthUIF"
        }
        let valuePointer = symbol.assumingMemoryBound(to: CFString?.self)
        return (valuePointer.pointee as String?) ?? "u_AuthUIF"
    }()

    public static let defaultQuery: KeychainQueryFunction = { query, item in
        SecItemCopyMatching(query, item)
    }

    public static let defaultSetUserInteractionAllowed: UserInteractionSetter = { allowed in
        _ = SecKeychainSetUserInteractionAllowed(allowed)
    }

    /// Serialises every lookup that touches the process-global interaction setting.
    ///
    /// `SecKeychainSetUserInteractionAllowed` is a process-wide boolean, not a scoped capability,
    /// so without one shared lock two overlapping reads corrupt each other: a scheduled read can
    /// suppress an overlapping user-initiated read, and two scheduled reads can re-enable interaction
    /// while the other is still mid-lookup, letting the dialog through.
    ///
    /// All intents take this lock because every intent now suppresses prompt interaction in the
    /// framework lookup.
    private static let interactionLock = NSLock()

    private let service: String
    private let queryFunction: KeychainQueryFunction
    private let userInteractionSetter: UserInteractionSetter
    private let fallbackSource: (any ReadOnlyCredentialSource)?

    public init(
        service: String = "Claude Code-credentials",
        queryFunction: @escaping KeychainQueryFunction = KeychainReadOnlyCredentialSource.defaultQuery,
        userInteractionSetter: @escaping UserInteractionSetter = KeychainReadOnlyCredentialSource.defaultSetUserInteractionAllowed,
        fallbackSource: (any ReadOnlyCredentialSource)? = nil
    ) {
        self.service = service
        self.queryFunction = queryFunction
        self.userInteractionSetter = userInteractionSetter
        self.fallbackSource = fallbackSource
    }

    public func currentCredential(intent: Intent = .scheduled) throws -> ObservedAccessCredential {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        // Suppressed on every intent, user-initiated included. A manual framework grant was
        // observed not to persist reliably across external Claude Code credential updates.
        // Measured 2026-09-06: after an external update, a framework prompt recurred on Refresh,
        // while the fallback read the item without prompting. The framework lookup therefore
        // suppresses UI on all intents and delegates ACL refusals to the injected fallback.
        query[kSecUseAuthenticationUI as String] = Self.authenticationUIFailValue

        var item: CFTypeRef?
        let status: OSStatus

        // kSecUseAuthenticationUIFail alone does NOT suppress this prompt. Measured 2026-09-02
        // against the real item: with the flag alone securityd still showed the dialog and returned
        // -128 after 1.91s; adding the suppression below returned in 0.00s with no dialog. The flag
        // governs the LocalAuthentication prompt; this item is gated by a legacy keychain ACL, and
        // only the deprecated call suppresses that one.
        //
        // Scoped to a `do` block so the lock is released and the global restored as soon as the
        // lookup returns, rather than being held across the JSON parsing below.
        do {
            Self.interactionLock.lock()
            userInteractionSetter(false)
            defer {
                // Order matters: restore the global BEFORE unlocking, so the next waiter never
                // observes a suppressed setting it did not ask for.
                userInteractionSetter(true)
                Self.interactionLock.unlock()
            }
            status = queryFunction(query as CFDictionary, &item)
        }

        // When the in-process read is refused with an ACL status (-25308 or -25293), delegate
        // to the single persistent fallback credential source.
        let refusedByACL = (status == errSecInteractionNotAllowed || status == errSecAuthFailed)
        if refusedByACL, let fallbackSource {
            return try fallbackSource.currentCredential(intent: intent)
        }

        if status == errSecItemNotFound {
            throw ReadFailure.unavailable(.credentialMissing)
        }

        // -128 is errSecUserCanceled: the dialog was shown and the user chose Deny.
        if status == errSecUserCanceled {
            throw ReadFailure.unavailable(.authorizationDeclined)
        }

        // -25308 is errSecInteractionNotAllowed. -25293 is errSecAuthFailed.
        // Both indicate unasked authorization when interaction is suppressed.
        if refusedByACL {
            throw ReadFailure.unavailable(.authorizationNeededNotAsked)
        }

        guard status == errSecSuccess else {
            throw ReadFailure.transport("Keychain read failed with OSStatus \(status)")
        }

        guard let data = item as? Data else {
            throw ReadFailure.invalidPayload("Keychain returned item that is not Data")
        }

        return try Self.credential(fromKeychainPayload: data)
    }

    /// Shared decoder for Claude OAuth credentials payload from keychain.
    public static func credential(fromKeychainPayload data: Data) throws -> ObservedAccessCredential {
        guard
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let oauth = root["claudeAiOauth"] as? [String: Any],
            let token = oauth["accessToken"] as? String,
            !token.isEmpty
        else {
            throw ReadFailure.invalidPayload("Keychain data does not contain valid claudeAiOauth.accessToken")
        }

        var expiryDate: Date?
        if let ms = oauth["expiresAt"] as? Double {
            expiryDate = Date(timeIntervalSince1970: ms / 1000)
        } else if let msNum = oauth["expiresAt"] as? NSNumber {
            expiryDate = Date(timeIntervalSince1970: msNum.doubleValue / 1000)
        }

        return ObservedAccessCredential(accessToken: SecretString(token), expiresAt: expiryDate)
    }
}
