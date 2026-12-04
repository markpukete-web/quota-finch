import Foundation
import SQLite3
import Darwin

// MARK: - Local Validation Data Types

public struct SchemaSummary: Equatable, Sendable {
    public let version: Int
    public let lastCompatibleVersion: Int

    public init(version: Int, lastCompatibleVersion: Int) {
        self.version = version
        self.lastCompatibleVersion = lastCompatibleVersion
    }
}

public struct CookieSummary: Equatable, Sendable {
    public let count: Int
    public let valid: Bool

    public init(count: Int, valid: Bool) {
        self.count = count
        self.valid = valid
    }
}

public enum LocalValidationOutcome: Equatable, Sendable {
    case notAttempted
    case success(schema: SchemaSummary, cookies: [String: CookieSummary])
    case unavailable(reason: String, sqliteCode: Int32? = nil)

    public var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

/// Receives only the locally validated sessionKey payload and canonical lastActiveOrg payload.
/// It is invoked at most once, after all SQLite, cookie, and post-read identity checks pass.
public typealias LocalValidatedCredentialsCallback = @Sendable (Data, Data) -> Void

// MARK: - Thread-Safe Outcome Holder (B1)

public final class LocalValidationHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var _outcome: LocalValidationOutcome = .notAttempted

    public init() {}

    public func setOutcome(_ outcome: LocalValidationOutcome) {
        lock.lock()
        defer { lock.unlock() }
        _outcome = outcome
    }

    public func getOutcome() -> LocalValidationOutcome {
        lock.lock()
        defer { lock.unlock() }
        return _outcome
    }
}

// MARK: - Validation Primitives (RFC 6265 & Canonical UUID)

public func isValidCookieOctets(_ data: Data) -> Bool {
    guard !data.isEmpty else { return false }
    for b in data {
        switch b {
        case 0x21, 0x23...0x2B, 0x2D...0x3A, 0x3C...0x5B, 0x5D...0x7E:
            continue
        default:
            return false
        }
    }
    return true
}

public func canonicalUUIDPayload(_ data: Data) -> Data? {
    guard data.count == 36,
          data.allSatisfy({ $0 < 0x80 }),
          let value = String(data: data, encoding: .utf8),
          let uuid = UUID(uuidString: value) else {
        return nil
    }
    let canonical = uuid.uuidString.lowercased()
    guard canonical == value.lowercased() else { return nil }
    return Data(canonical.utf8)
}

public func isValidUUID(_ data: Data) -> Bool {
    canonicalUUIDPayload(data) != nil
}


// MARK: - Core SQLite & Filesystem Inspection

public typealias SQLiteStepFn = (OpaquePointer?) -> Int32
public typealias LstatPathFn = (String, UnsafeMutablePointer<stat>) -> Int32

private let maximumBlobBytes = 65_536
private let maximumFileBytes: off_t = 128 * 1024 * 1024
private let chromiumEpochMicroseconds: Int64 = 11_644_473_600_000_000

public func chromiumMicroseconds(forUnixSeconds unixSeconds: TimeInterval) -> Int64? {
    let unixMicroseconds = unixSeconds * 1_000_000
    guard unixMicroseconds.isFinite,
          let truncatedUnixMicroseconds = Int64(exactly: unixMicroseconds.rounded(.towardZero)) else {
        return nil
    }
    let (chromiumMicroseconds, overflow) = truncatedUnixMicroseconds.addingReportingOverflow(chromiumEpochMicroseconds)
    guard !overflow else {
        return nil
    }
    return chromiumMicroseconds
}

private struct FileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
}

private struct FileObservation {
    let path: String
    let identity: FileIdentity?
}

private func exactText(_ statement: OpaquePointer?, column: Int32, maximumBytes: Int32) -> String? {
    guard sqlite3_column_type(statement, column) == SQLITE_TEXT else { return nil }
    let byteCount = sqlite3_column_bytes(statement, column)
    guard byteCount >= 0, byteCount <= maximumBytes else { return nil }
    if byteCount == 0 { return "" }
    guard let pointer = sqlite3_column_text(statement, column) else { return nil }
    let bytes = Data(bytes: pointer, count: Int(byteCount))
    guard !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else { return nil }
    return text
}

private func boundedBlob(_ statement: OpaquePointer?, column: Int32, maximumBytes: Int32) -> Data? {
    guard sqlite3_column_type(statement, column) == SQLITE_BLOB else { return nil }
    let byteCount = sqlite3_column_bytes(statement, column)
    guard byteCount >= 0, byteCount <= maximumBytes else { return nil }
    if byteCount == 0 { return Data() }
    guard let pointer = sqlite3_column_blob(statement, column) else { return nil }
    return Data(bytes: pointer, count: Int(byteCount))
}

private func canonicalNonnegativeDecimal(_ bytes: Data) -> Int64? {
    guard !bytes.isEmpty,
          bytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
          bytes.count == 1 || bytes.first != 0x30,
          let text = String(data: bytes, encoding: .utf8) else {
        return nil
    }
    return Int64(text)
}

private func hasSafeParentChain(_ cookiesPath: String, lstatPath: LstatPathFn) -> Bool {
    guard cookiesPath.hasPrefix("/"), !cookiesPath.contains("/../"), !cookiesPath.hasSuffix("/..") else {
        return false
    }
    let parentPath = URL(fileURLWithPath: cookiesPath).deletingLastPathComponent().path
    let components = parentPath.split(separator: "/")
    var currentPath = "/"
    var rootStat = stat()
    guard lstatPath(currentPath, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else {
        return false
    }
    for component in components {
        currentPath = currentPath == "/" ? "/\(component)" : "\(currentPath)/\(component)"
        var directoryStat = stat()
        guard lstatPath(currentPath, &directoryStat) == 0,
              (directoryStat.st_mode & S_IFMT) == S_IFDIR else {
            return false
        }
        if currentPath == parentPath, directoryStat.st_uid != getuid() {
            return false
        }
    }
    return true
}

public func inspectLocalCookies(
    cookiesPath: String,
    passwordData: Data,
    currentTimeChromiumMicroseconds: Int64? = nil,
    sqliteStep: SQLiteStepFn = { sqlite3_step($0) },
    lstatPath: LstatPathFn = { path, output in lstat(path, output) },
    beforeAfterIdentityCheck: (() -> Void)? = nil,
    validatedCredentialsCallback: @escaping LocalValidatedCredentialsCallback = { _, _ in }
) -> LocalValidationOutcome {
    guard !passwordData.isEmpty, passwordData.count <= 1024,
          let passwordStr = String(data: passwordData, encoding: .utf8) else {
        return .unavailable(reason: "invalid_password_data")
    }
    guard let aesKey = deriveAES128Key(password: passwordStr) else {
        return .unavailable(reason: "key_derivation_failed")
    }
    guard hasSafeParentChain(cookiesPath, lstatPath: lstatPath) else {
        return .unavailable(reason: "unsafe_parent_metadata")
    }

    let filesToCheck = [cookiesPath, cookiesPath + "-wal", cookiesPath + "-shm"]
    var observations: [FileObservation] = []
    for file in filesToCheck {
        var fileStat = stat()
        if lstatPath(file, &fileStat) == 0 {
            guard (fileStat.st_mode & S_IFMT) == S_IFREG, fileStat.st_uid == getuid() else {
                return .unavailable(reason: "unsafe_file_metadata")
            }
            guard fileStat.st_size >= 0, fileStat.st_size <= maximumFileBytes else {
                return .unavailable(reason: "file_size_bound")
            }
            observations.append(FileObservation(path: file, identity: FileIdentity(device: fileStat.st_dev, inode: fileStat.st_ino)))
        } else {
            guard errno == ENOENT else {
                return .unavailable(reason: "unsafe_file_metadata")
            }
            observations.append(FileObservation(path: file, identity: nil))
        }
    }
    guard observations[0].identity != nil else {
        return .unavailable(reason: "absent")
    }
    if observations[1].identity != nil && observations[2].identity == nil {
        return .unavailable(reason: "wal_without_shm")
    }

    var db: OpaquePointer? = nil
    let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
    let openCode = sqlite3_open_v2(cookiesPath, &db, flags, nil)
    guard openCode == SQLITE_OK, let db = db else {
        return .unavailable(reason: "sqlite_open_failed", sqliteCode: openCode)
    }
    defer { sqlite3_close(db) }
    sqlite3_busy_timeout(db, 100)

    var tempStmt: OpaquePointer? = nil
    guard sqlite3_prepare_v2(db, "PRAGMA temp_store = MEMORY;", -1, &tempStmt, nil) == SQLITE_OK,
          let validTempStmt = tempStmt else {
        return .unavailable(reason: "temp_store_failed", sqliteCode: sqlite3_errcode(db))
    }
    let tempStep = sqlite3_step(validTempStmt)
    sqlite3_finalize(validTempStmt)
    guard tempStep == SQLITE_DONE else {
        return .unavailable(reason: "temp_store_failed", sqliteCode: tempStep)
    }

    var beginStmt: OpaquePointer? = nil
    guard sqlite3_prepare_v2(db, "BEGIN DEFERRED;", -1, &beginStmt, nil) == SQLITE_OK,
          let validBeginStmt = beginStmt else {
        return .unavailable(reason: "transaction_failed", sqliteCode: sqlite3_errcode(db))
    }
    let beginStep = sqlite3_step(validBeginStmt)
    sqlite3_finalize(validBeginStmt)
    guard beginStep == SQLITE_DONE else {
        return .unavailable(reason: "transaction_failed", sqliteCode: beginStep)
    }
    defer {
        var rollbackStmt: OpaquePointer? = nil
        if sqlite3_prepare_v2(db, "ROLLBACK;", -1, &rollbackStmt, nil) == SQLITE_OK,
           let validRollback = rollbackStmt {
            _ = sqlite3_step(validRollback)
            sqlite3_finalize(validRollback)
        }
    }

    let metaQuery = """
    SELECT typeof(key), length(CAST(key AS BLOB)),
           CASE WHEN typeof(key) = 'text' AND length(CAST(key AS BLOB)) <= 32 THEN CAST(key AS BLOB) ELSE NULL END,
           typeof(value), length(CAST(value AS BLOB)),
           CASE WHEN typeof(value) = 'text' AND length(CAST(value AS BLOB)) <= 8 THEN CAST(value AS BLOB) ELSE NULL END,
           CASE WHEN typeof(value) = 'integer' THEN value ELSE NULL END
    FROM meta
    WHERE key IN ('version', 'last_compatible_version')
    LIMIT 3;
    """
    var metaStmt: OpaquePointer? = nil
    guard sqlite3_prepare_v2(db, metaQuery, -1, &metaStmt, nil) == SQLITE_OK, let metaStmt = metaStmt else {
        return .unavailable(reason: "schema_projection_unavailable", sqliteCode: sqlite3_errcode(db))
    }
    defer { sqlite3_finalize(metaStmt) }

    var versions: [String: Int64] = [:]
    var metaTerminal: Int32 = SQLITE_OK
    while true {
        metaTerminal = sqliteStep(metaStmt)
        if metaTerminal != SQLITE_ROW { break }

        guard exactText(metaStmt, column: 0, maximumBytes: 8) == "text",
              sqlite3_column_type(metaStmt, 1) == SQLITE_INTEGER else {
            return .unavailable(reason: "invalid_schema_metadata")
        }
        let keyLength = sqlite3_column_int64(metaStmt, 1)
        guard keyLength >= 0, keyLength <= 32,
              let keyBytes = boundedBlob(metaStmt, column: 2, maximumBytes: 32),
              Int64(keyBytes.count) == keyLength,
              !keyBytes.contains(0),
              let key = String(data: keyBytes, encoding: .utf8),
              key == "version" || key == "last_compatible_version",
              versions[key] == nil else {
            return .unavailable(reason: "invalid_schema_metadata")
        }

        guard let valueType = exactText(metaStmt, column: 3, maximumBytes: 8),
              sqlite3_column_type(metaStmt, 4) == SQLITE_INTEGER else {
            return .unavailable(reason: "invalid_schema_metadata")
        }
        let valueLength = sqlite3_column_int64(metaStmt, 4)
        guard valueLength >= 0 else {
            return .unavailable(reason: "invalid_schema_metadata")
        }
        let value: Int64
        switch valueType {
        case "integer":
            guard sqlite3_column_type(metaStmt, 6) == SQLITE_INTEGER else {
                return .unavailable(reason: "invalid_schema_metadata")
            }
            value = sqlite3_column_int64(metaStmt, 6)
        case "text":
            guard valueLength <= 8,
                  let valueBytes = boundedBlob(metaStmt, column: 5, maximumBytes: 8),
                  Int64(valueBytes.count) == valueLength,
                  let parsed = canonicalNonnegativeDecimal(valueBytes) else {
                return .unavailable(reason: "invalid_schema_metadata")
            }
            value = parsed
        default:
            return .unavailable(reason: "invalid_schema_metadata")
        }
        guard value >= 0 else {
            return .unavailable(reason: "invalid_schema_metadata")
        }
        versions[key] = value
    }
    // A SELECT loop must reach SQLITE_DONE to guarantee complete metadata traversal.
    // Halting on SQLITE_ERROR/SQLITE_BUSY would risk operating on partially loaded schema.
    guard metaTerminal == SQLITE_DONE else {
        return .unavailable(reason: "metadata_read_failed", sqliteCode: metaTerminal)
    }
    guard let version = versions["version"],
          let lastCompat = versions["last_compatible_version"],
          versions.count == 2 else {
        return .unavailable(reason: "schema_missing")
    }
    guard version == 24, lastCompat <= 24 else {
        return .unavailable(reason: "schema_version_unsupported")
    }

    let cookieQuery = """
    SELECT name, host_key, path,
           CASE WHEN typeof(encrypted_value) = 'blob' AND length(encrypted_value) <= 65536 THEN encrypted_value ELSE zeroblob(0) END,
           typeof(encrypted_value), length(encrypted_value), expires_utc, is_secure, is_httponly
    FROM cookies
    WHERE name IN ('sessionKey', 'sessionKeyV2', 'sessionKeyV3', 'lastActiveOrg')
      AND host_key IN ('claude.ai', '.claude.ai')
      AND path = '/'
    LIMIT 65;
    """
    var cookieStmt: OpaquePointer? = nil
    guard sqlite3_prepare_v2(db, cookieQuery, -1, &cookieStmt, nil) == SQLITE_OK, let cookieStmt = cookieStmt else {
        return .unavailable(reason: "schema_projection_unavailable", sqliteCode: sqlite3_errcode(db))
    }
    defer { sqlite3_finalize(cookieStmt) }

    let allowedNames: Set<String> = ["sessionKey", "sessionKeyV2", "sessionKeyV3", "lastActiveOrg"]
    var totalRows = 0
    var seenApplicableNames = Set<String>()
    var validatedSessionKeyPayload: Data?
    var canonicalLastActiveOrgPayload: Data?
    var cookieResults: [String: CookieSummary] = [
        "sessionKey": CookieSummary(count: 0, valid: false),
        "sessionKeyV2": CookieSummary(count: 0, valid: false),
        "sessionKeyV3": CookieSummary(count: 0, valid: false),
        "lastActiveOrg": CookieSummary(count: 0, valid: false)
    ]
    let now: Int64
    if let injectedNow = currentTimeChromiumMicroseconds {
        now = injectedNow
    } else {
        guard let convertedNow = chromiumMicroseconds(forUnixSeconds: Date().timeIntervalSince1970) else {
            return .unavailable(reason: "invalid_current_time")
        }
        now = convertedNow
    }

    var cookieTerminal: Int32 = SQLITE_OK
    while true {
        cookieTerminal = sqliteStep(cookieStmt)
        if cookieTerminal != SQLITE_ROW { break }
        totalRows += 1
        guard totalRows <= 64 else {
            return .unavailable(reason: "candidate_count_bound")
        }
        guard sqlite3_column_type(cookieStmt, 0) == SQLITE_TEXT,
              sqlite3_column_type(cookieStmt, 1) == SQLITE_TEXT,
              sqlite3_column_type(cookieStmt, 2) == SQLITE_TEXT,
              sqlite3_column_type(cookieStmt, 3) == SQLITE_BLOB,
              sqlite3_column_type(cookieStmt, 5) == SQLITE_INTEGER,
              sqlite3_column_type(cookieStmt, 6) == SQLITE_INTEGER,
              sqlite3_column_type(cookieStmt, 7) == SQLITE_INTEGER,
              sqlite3_column_type(cookieStmt, 8) == SQLITE_INTEGER,
              let name = exactText(cookieStmt, column: 0, maximumBytes: 32),
              let host = exactText(cookieStmt, column: 1, maximumBytes: 16),
              let path = exactText(cookieStmt, column: 2, maximumBytes: 8),
              exactText(cookieStmt, column: 4, maximumBytes: 8) == "blob" else {
            return .unavailable(reason: "invalid_column_type")
        }
        guard allowedNames.contains(name),
              host == "claude.ai" || host == ".claude.ai",
              path == "/" else {
            return .unavailable(reason: "invalid_cookie_identity")
        }

        let blobLength = sqlite3_column_int64(cookieStmt, 5)
        guard blobLength >= 0, blobLength <= Int64(maximumBlobBytes) else {
            return .unavailable(reason: "blob_size_exceeded")
        }
        let blobByteCount = sqlite3_column_bytes(cookieStmt, 3)
        // Defense-in-depth on blob extraction: verify SQLite reported byte count against
        // length(encrypted_value) column to prevent reading truncated or corrupted memory into Data.
        guard blobByteCount >= 0,
              blobByteCount <= Int32(maximumBlobBytes),
              Int64(blobByteCount) == blobLength else {
            return .unavailable(reason: "blob_copy_bound")
        }

        let isSecure = sqlite3_column_int64(cookieStmt, 7)
        let isHttpOnly = sqlite3_column_int64(cookieStmt, 8)
        guard (isSecure == 0 || isSecure == 1), (isHttpOnly == 0 || isHttpOnly == 1) else {
            return .unavailable(reason: "invalid_cookie_flags")
        }
        guard isSecure == 1 else {
            return .unavailable(reason: "insecure_cookie")
        }
        if name != "lastActiveOrg" {
            guard isHttpOnly == 1 else {
                return .unavailable(reason: "httponly_required")
            }
        }

        // Both '.claude.ai' and 'claude.ai' are matched in the cookie query. If both rows exist,
        // selecting one would be ambiguous; reject duplicate names across permitted hosts.
        guard !seenApplicableNames.contains(name) else {
            return .unavailable(reason: "duplicate_applicable_cookie")
        }
        seenApplicableNames.insert(name)

        let expiresUtc = sqlite3_column_int64(cookieStmt, 6)
        guard expiresUtc >= 0 else {
            return .unavailable(reason: "invalid_expiry")
        }
        if expiresUtc > 0 && expiresUtc <= now {
            return .unavailable(reason: "expired")
        }

        guard blobByteCount > 0, let blobBytes = sqlite3_column_blob(cookieStmt, 3) else {
            return .unavailable(reason: "decryption_failed")
        }
        let blobData = Data(bytes: blobBytes, count: Int(blobByteCount))
        let payload: Data
        do {
            payload = try decryptCandidate(encryptedBlob: blobData, hostKey: host, key: aesKey)
        } catch {
            return .unavailable(reason: "decryption_failed")
        }
        if name == "lastActiveOrg" {
            guard let canonicalPayload = canonicalUUIDPayload(payload) else {
                return .unavailable(reason: "invalid_last_active_org")
            }
            canonicalLastActiveOrgPayload = canonicalPayload
        } else {
            guard isValidCookieOctets(payload) else {
                return .unavailable(reason: "invalid_cookie_octets")
            }
            if name == "sessionKey" {
                validatedSessionKeyPayload = payload
            }
        }
        cookieResults[name] = CookieSummary(count: 1, valid: true)
    }
    // Guarantee that cookie query stepped to completion (SQLITE_DONE). If reading cookies aborted
    // prematurely due to I/O error, do not treat partial results as a complete credential state.
    guard cookieTerminal == SQLITE_DONE else {
        return .unavailable(reason: "cookie_read_failed", sqliteCode: cookieTerminal)
    }
    guard cookieResults["sessionKey"]?.count == 1, cookieResults["sessionKey"]?.valid == true else {
        return .unavailable(reason: "missing_session_key")
    }
    guard cookieResults["lastActiveOrg"]?.count == 1, cookieResults["lastActiveOrg"]?.valid == true else {
        return .unavailable(reason: "missing_last_active_org")
    }

    beforeAfterIdentityCheck?()
    for observation in observations {
        var afterStat = stat()
        if lstatPath(observation.path, &afterStat) == 0 {
            let afterIdentity = FileIdentity(device: afterStat.st_dev, inode: afterStat.st_ino)
            // Detect post-read sidecar substitution or late appearance. If a WAL or SHM file appeared
            // or changed identity between initial stat and query completion, results cannot be trusted.
            guard afterIdentity == observation.identity else {
                return .unavailable(reason: "file_identity_changed")
            }
        } else {
            guard errno == ENOENT else {
                return .unavailable(reason: "unsafe_file_metadata")
            }
            guard observation.identity == nil else {
                return .unavailable(reason: "file_identity_changed")
            }
        }
    }
    guard let validatedSessionKeyPayload, let canonicalLastActiveOrgPayload else {
        return .unavailable(reason: "missing_validated_credentials")
    }
    validatedCredentialsCallback(validatedSessionKeyPayload, canonicalLastActiveOrgPayload)
    return .success(
        schema: SchemaSummary(version: Int(version), lastCompatibleVersion: Int(lastCompat)),
        cookies: cookieResults
    )
}

// MARK: - Shared Local Validation Entry Point

public func defaultClaudeCookiesPath(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
    homeDirectory.appendingPathComponent("Library/Application Support/Claude/Cookies").path
}

public struct LocalValidationResult: Sendable {
    public let accessOutcome: AccessOutcome
    public let localOutcome: LocalValidationOutcome

    public init(accessOutcome: AccessOutcome, localOutcome: LocalValidationOutcome) {
        self.accessOutcome = accessOutcome
        self.localOutcome = localOutcome
    }

    public var isSuccess: Bool {
        accessOutcome.token == "accessible" && accessOutcome.statusCode == 0 && localOutcome.isSuccess
    }
}

public func validateLocalStore(
    cookiesPath: String = defaultClaudeCookiesPath(),
    currentTimeChromiumMicroseconds: Int64? = nil,
    queryFn: KeychainQueryFn = defaultKeychainQuery,
    getInteractionFn: GetInteractionFn = defaultGetInteraction,
    setInteractionFn: SetInteractionFn = defaultSetInteraction,
    symbolResolver: SymbolResolverFn = defaultSymbolResolver,
    handlerInstaller: HandlerInstallerFn = installDeadlineHandler,
    validatedCredentialsCallback: @escaping LocalValidatedCredentialsCallback = { _, _ in }
) -> LocalValidationResult {
    let holder = LocalValidationHolder()

    let queryWrapper: KeychainQueryFn = { dict, itemPtr in
        let status = queryFn(dict, itemPtr)
        guard status == errSecSuccess else { return status }

        // Redundant pre-decrypt trust boundary guard: nonempty Data <= 1024 and valid UTF-8
        guard let rawItem = itemPtr?.pointee,
              let data = rawItem as? Data,
              !data.isEmpty,
              data.count <= 1024,
              String(data: data, encoding: .utf8) != nil else {
            holder.setOutcome(.unavailable(reason: "invalid_password_data"))
            return status
        }

        let localOutcome = inspectLocalCookies(
            cookiesPath: cookiesPath,
            passwordData: data,
            currentTimeChromiumMicroseconds: currentTimeChromiumMicroseconds,
            validatedCredentialsCallback: validatedCredentialsCallback
        )
        holder.setOutcome(localOutcome)
        return status
    }

    let accessOutcome = runAccessCheck(
        mode: .check,
        queryFn: queryWrapper,
        getInteractionFn: getInteractionFn,
        setInteractionFn: setInteractionFn,
        symbolResolver: symbolResolver,
        handlerInstaller: handlerInstaller
    )

    let localOutcome = holder.getOutcome()
    return LocalValidationResult(accessOutcome: accessOutcome, localOutcome: localOutcome)
}

