import Foundation
import Security

public struct Credentials: Equatable {
    public let accessToken: String
    public let refreshToken: String?
    public let expiresAt: Date?
    public let subscriptionType: String?

    public func isExpired(at now: Date) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= now
    }
}

/// A parsed credential together with the **complete raw blob** it came from.
///
/// Both halves matter. The parsed view is what the app reasons about; the raw blob
/// carries fields this app does not understand and must not drop when it merges a
/// refreshed token back in.
///
/// Carrying them together is what makes the authoritative in-memory lifecycle
/// possible: a refresh can produce a whole new snapshot without anyone re-reading
/// storage to reconstruct the parts.
public struct CredentialSnapshot: Equatable {
    public let blob: Data
    public let credentials: Credentials

    public init(blob: Data) throws {
        self.blob = blob
        self.credentials = try CredentialCoding.parse(blob)
    }

    /// Produces the next snapshot by merging refreshed values into *this* blob, so
    /// unknown keys survive.
    public func merging(accessToken: String, refreshToken: String?, expiresAt: Date?) throws -> CredentialSnapshot {
        guard
            var root = try JSONSerialization.jsonObject(with: blob) as? [String: Any],
            var oauth = root["claudeAiOauth"] as? [String: Any]
        else { throw CredentialsError.malformed }

        oauth["accessToken"] = accessToken
        if let refreshToken { oauth["refreshToken"] = refreshToken }
        if let expiresAt { oauth["expiresAt"] = expiresAt.timeIntervalSince1970 * 1000 }
        root["claudeAiOauth"] = oauth

        return try CredentialSnapshot(blob: try JSONSerialization.data(withJSONObject: root))
    }
}

public enum CredentialsError: Error, Equatable {
    case notFound
    case malformed
    case writeFailed(OSStatus)
}

public enum CredentialCoding {
    public static func parse(_ data: Data) throws -> Credentials {
        guard
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let oauth = root["claudeAiOauth"] as? [String: Any],
            let token = oauth["accessToken"] as? String
        else { throw CredentialsError.malformed }

        var expiry: Date?
        if let milliseconds = oauth["expiresAt"] as? Double {
            expiry = Date(timeIntervalSince1970: milliseconds / 1000)
        }

        return Credentials(
            accessToken: token,
            refreshToken: oauth["refreshToken"] as? String,
            expiresAt: expiry,
            subscriptionType: oauth["subscriptionType"] as? String
        )
    }
}

/// Owns the one true credential snapshot for the lifetime of the process.
///
/// # The defect this exists to remove
///
/// Storage is read **once**. Every refresh takes the snapshot it already holds and
/// returns a new one; nothing reconstructs a snapshot by reading storage again.
///
/// The previous version got this half right. `UsageFetcher` kept the renewed
/// credentials, but `TokenRefresher` still began each refresh by re-reading the
/// keychain — and `SecItemCopyMatching` can serve a process its cached, pre-write
/// copy. The second refresh could therefore replay an **already-rotated refresh
/// token**. Replaying a consumed refresh token is the classic signature of a stolen
/// one, and a server is entitled to revoke the whole token family in response, which
/// would sign the user out of every Claude Code surface at once.
///
/// Note what is deliberately *not* done here: no `/usr/bin/security`, ever. Spawning
/// a fresh process to dodge the framework cache is what produced the storm of
/// keychain dialogs, and it must not return to the refresh or polling path.
public final class CredentialAuthority {
    private let storage: CredentialStorage
    private let lock = NSLock()
    private var held: CredentialSnapshot?

    public init(storage: CredentialStorage) {
        self.storage = storage
    }

    /// The authoritative snapshot, read through to storage only on first use.
    public func current() throws -> CredentialSnapshot {
        lock.lock()
        if let held {
            lock.unlock()
            return held
        }
        lock.unlock()

        let snapshot = try CredentialSnapshot(blob: try storage.read())

        lock.lock()
        held = snapshot
        lock.unlock()
        return snapshot
    }

    /// Adopts the snapshot produced by a refresh. This is the only routine way the
    /// held value changes.
    public func adopt(_ snapshot: CredentialSnapshot) {
        lock.lock()
        held = snapshot
        lock.unlock()
    }

    public func persist(_ snapshot: CredentialSnapshot) throws {
        try storage.write(snapshot.blob)
        adopt(snapshot)
    }

    /// One in-process re-read, for the single case where the server rejects a token
    /// we believed was good — meaning someone else (the CLI) may have rotated it.
    ///
    /// Returns the new snapshot if storage genuinely differs, otherwise `nil`. A
    /// `nil` means we cannot recover locally and the caller must surface an
    /// actionable state rather than refreshing again.
    @discardableResult
    public func reconcileWithStorage() throws -> CredentialSnapshot? {
        let fresh = try CredentialSnapshot(blob: try storage.read())

        lock.lock()
        let unchanged = held?.blob == fresh.blob
        if !unchanged { held = fresh }
        lock.unlock()

        return unchanged ? nil : fresh
    }
}

/// The real keychain, reading and writing Claude Code's entry.
public final class KeychainCredentialStorage: CredentialStorage {
    public let service: String

    public init(service: String = "Claude Code-credentials") {
        self.service = service
    }

    public func read() throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            throw CredentialsError.notFound
        }
        return data
    }

    public func write(_ data: Data) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard status == errSecSuccess else { throw CredentialsError.writeFailed(status) }
    }
}
