import Darwin
import Foundation
import SQLite3
import CommonCrypto
import CryptoKit
import XCTest
@testable import UsageBarClaudeDesktopHelperSupport

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

// MARK: - Fixture Helpers

private func dataFromHex(_ hex: String) -> Data {
    var data = Data()
    var index = hex.startIndex
    while index < hex.endIndex {
        let nextIndex = hex.index(index, offsetBy: 2)
        if let byte = UInt8(hex[index..<nextIndex], radix: 16) { data.append(byte) }
        index = nextIndex
    }
    return data
}

private func makeSyntheticBlob(
    payload: String,
    hostKey: String,
    key: Data,
    prefix: Data = Data([0x76, 0x31, 0x30]),
    overrideHostHash: Data? = nil
) -> Data {
    let hostHash = overrideHostHash ?? Data(SHA256.hash(data: Data(hostKey.utf8)))
    var plaintext = hostHash
    plaintext.append(Data(payload.utf8))

    let iv = Data(repeating: 0x20, count: 16)
    var ciphertext = Data(count: plaintext.count + 16)
    var numBytesEncrypted: size_t = 0

    let status = key.withUnsafeBytes { keyBytes in
        iv.withUnsafeBytes { ivBytes in
            plaintext.withUnsafeBytes { plainBytes in
                ciphertext.withUnsafeMutableBytes { cipherBytes in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyBytes.baseAddress,
                        16,
                        ivBytes.baseAddress,
                        plainBytes.baseAddress,
                        plaintext.count,
                        cipherBytes.baseAddress,
                        cipherBytes.count,
                        &numBytesEncrypted
                    )
                }
            }
        }
    }
    guard status == kCCSuccess else { fatalError("Encryption failed") }
    var blob = prefix
    blob.append(ciphertext.prefix(numBytesEncrypted))
    return blob
}

private typealias CookieFixture = (name: String, host: String, path: String, blob: Data, expires: Int64, secure: Int64, httponly: Int64)

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private func insertCookie(_ cookie: CookieFixture, into db: OpaquePointer) {
    var stmt: OpaquePointer? = nil
    let insertSQL = "INSERT INTO cookies VALUES (?, ?, ?, ?, ?, ?, ?);"
    guard sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt else {
        fatalError("Prepare insert failed")
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, cookie.name, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 2, cookie.host, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 3, cookie.path, -1, sqliteTransient)
    _ = cookie.blob.withUnsafeBytes { pointer in
        sqlite3_bind_blob(stmt, 4, pointer.baseAddress, Int32(cookie.blob.count), sqliteTransient)
    }
    sqlite3_bind_int64(stmt, 5, cookie.expires)
    sqlite3_bind_int64(stmt, 6, cookie.secure)
    sqlite3_bind_int64(stmt, 7, cookie.httponly)
    guard sqlite3_step(stmt) == SQLITE_DONE else { fatalError("Insert step failed") }
}

private func createDatabaseFixture(
    path: String,
    version: Int = 24,
    lastCompat: Int = 24,
    cookies: [CookieFixture] = [],
    walMode: Bool = false
) {
    var db: OpaquePointer? = nil
    guard sqlite3_open(path, &db) == SQLITE_OK, let db = db else { fatalError("Failed to create db") }
    defer { sqlite3_close(db) }

    if walMode {
        sqlite3_exec(db, "PRAGMA journal_mode = WAL;", nil, nil, nil)
    }

    let metaSQL = "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT); INSERT INTO meta VALUES ('version', '\(version)'), ('last_compatible_version', '\(lastCompat)');"
    guard sqlite3_exec(db, metaSQL, nil, nil, nil) == SQLITE_OK else { fatalError("Failed to init meta") }

    let cookiesSQL = "CREATE TABLE cookies (name TEXT, host_key TEXT, path TEXT, encrypted_value BLOB, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER);"
    guard sqlite3_exec(db, cookiesSQL, nil, nil, nil) == SQLITE_OK else { fatalError("Failed to init cookies") }

    for c in cookies {
        insertCookie(c, into: db)
    }
}

private func executeFixtureSQL(path: String, sql: String) {
    var db: OpaquePointer? = nil
    guard sqlite3_open(path, &db) == SQLITE_OK, let db = db else { fatalError("Failed to open fixture") }
    defer { sqlite3_close(db) }
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { fatalError("Fixture SQL failed") }
}

private func copyFixture(in dir: String, from source: String = "Cookies_main", to destination: String) {
    let manager = FileManager.default
    let sourcePath = "\(dir)/\(source)"
    let destinationPath = "\(dir)/\(destination)"
    try? manager.removeItem(atPath: destinationPath)
    do {
        try manager.copyItem(atPath: sourcePath, toPath: destinationPath)
    } catch {
        fatalError("Fixture copy failed")
    }
}

private func createCustomDatabaseFixture(path: String, metaSQL: String, cookiesSQL: String, cookies: [CookieFixture]) {
    var db: OpaquePointer? = nil
    guard sqlite3_open(path, &db) == SQLITE_OK, let db = db else { fatalError("Failed to create custom db") }
    defer { sqlite3_close(db) }
    guard sqlite3_exec(db, metaSQL, nil, nil, nil) == SQLITE_OK,
          sqlite3_exec(db, cookiesSQL, nil, nil, nil) == SQLITE_OK else {
        fatalError("Failed to initialize custom db")
    }
    for cookie in cookies {
        insertCookie(cookie, into: db)
    }
}

private func integerMetadataFixtureStorageIsVerified(path: String) -> Bool {
    var db: OpaquePointer? = nil
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
          let db = db else {
        return false
    }
    defer { sqlite3_close(db) }

    let query = """
    SELECT COUNT(*) = 2
    FROM meta
    WHERE key IN ('version', 'last_compatible_version')
      AND typeof(value) = 'integer'
      AND value = 24;
    """
    var statement: OpaquePointer? = nil
    guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK,
          let statement = statement else {
        return false
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW,
          sqlite3_column_type(statement, 0) == SQLITE_INTEGER,
          sqlite3_column_int64(statement, 0) == 1,
          sqlite3_step(statement) == SQLITE_DONE else {
        return false
    }
    return true
}

private func beginHeldWalFixture(in dir: String, fixedNow: Int64, testPassword: String) -> OpaquePointer {
    let manager = FileManager.default
    let walPath = "\(dir)/Cookies_wal"
    for path in [walPath, walPath + "-wal", walPath + "-shm", "\(dir)/Cookies_wal_main_only"] {
        try? manager.removeItem(atPath: path)
    }
    guard let testKey = deriveAES128Key(password: testPassword) else { fatalError("Key derivation failed") }
    let session = makeSyntheticBlob(payload: "test_session_token_cookie_octets_valid_12345", hostKey: ".claude.ai", key: testKey)
    let v3 = makeSyntheticBlob(payload: "test_session_token_cookie_octets_valid_12345_v3", hostKey: ".claude.ai", key: testKey)
    let org = makeSyntheticBlob(payload: "a1b2c3d4-e5f6-7890-abcd-ef1234567890", hostKey: ".claude.ai", key: testKey)

    var writer: OpaquePointer? = nil
    guard sqlite3_open_v2(walPath, &writer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
          let writer = writer else {
        fatalError("Failed to create WAL writer")
    }
    guard sqlite3_exec(writer, "PRAGMA journal_mode = WAL; PRAGMA wal_autocheckpoint = 0;", nil, nil, nil) == SQLITE_OK,
          sqlite3_exec(writer, "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT); INSERT INTO meta VALUES ('version', '24'), ('last_compatible_version', '24'); CREATE TABLE cookies (name TEXT, host_key TEXT, path TEXT, encrypted_value BLOB, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER);", nil, nil, nil) == SQLITE_OK else {
        sqlite3_close(writer)
        fatalError("Failed to initialize WAL fixture")
    }
    insertCookie((name: "sessionKeyV3", host: ".claude.ai", path: "/", blob: v3, expires: fixedNow + 10_000_000, secure: 1, httponly: 1), into: writer)
    insertCookie((name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: org, expires: fixedNow + 10_000_000, secure: 1, httponly: 0), into: writer)
    var logFrames: Int32 = 0
    var checkpointedFrames: Int32 = 0
    guard sqlite3_wal_checkpoint_v2(writer, nil, SQLITE_CHECKPOINT_TRUNCATE, &logFrames, &checkpointedFrames) == SQLITE_OK else {
        sqlite3_close(writer)
        fatalError("Failed to checkpoint WAL fixture")
    }
    createDatabaseFixture(
        path: "\(dir)/Cookies_wal_main_only",
        cookies: [
            (name: "sessionKeyV3", host: ".claude.ai", path: "/", blob: v3, expires: fixedNow + 10_000_000, secure: 1, httponly: 1),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: org, expires: fixedNow + 10_000_000, secure: 1, httponly: 0)
        ]
    )
    insertCookie((name: "sessionKey", host: ".claude.ai", path: "/", blob: session, expires: fixedNow + 10_000_000, secure: 1, httponly: 1), into: writer)
    guard manager.fileExists(atPath: walPath + "-wal"), manager.fileExists(atPath: walPath + "-shm") else {
        sqlite3_close(writer)
        fatalError("WAL sidecars absent")
    }
    return writer
}

private func prepareFixtures(in dir: String, fixedNow: Int64, testPassword: String) {
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

    guard let testKey = deriveAES128Key(password: testPassword) else { fatalError("Key derivation failed") }

    let syntheticSessionPayload = "test_session_token_cookie_octets_valid_12345"
    let syntheticOrgPayload = "a1b2c3d4-e5f6-7890-abcd-ef1234567890"

    let blobSession = makeSyntheticBlob(payload: syntheticSessionPayload, hostKey: ".claude.ai", key: testKey)
    let blobSession2 = makeSyntheticBlob(payload: syntheticSessionPayload, hostKey: "claude.ai", key: testKey)
    let blobV3 = makeSyntheticBlob(payload: syntheticSessionPayload + "_v3", hostKey: ".claude.ai", key: testKey)
    let blobOrg = makeSyntheticBlob(payload: syntheticOrgPayload, hostKey: ".claude.ai", key: testKey)

    // 1. Cookies_main
    createDatabaseFixture(
        path: "\(dir)/Cookies_main",
        version: 24,
        lastCompat: 24,
        cookies: [
            (name: "sessionKey", host: ".claude.ai", path: "/", blob: blobSession, expires: fixedNow + 10_000_000, secure: 1, httponly: 1),
            (name: "sessionKeyV3", host: ".claude.ai", path: "/", blob: blobV3, expires: fixedNow + 10_000_000, secure: 1, httponly: 1),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: fixedNow + 10_000_000, secure: 1, httponly: 0)
        ],
        walMode: false
    )

    // 3. Cookies_dup
    createDatabaseFixture(
        path: "\(dir)/Cookies_dup",
        version: 24,
        lastCompat: 24,
        cookies: [
            (name: "sessionKey", host: ".claude.ai", path: "/", blob: blobSession, expires: fixedNow + 10_000_000, secure: 1, httponly: 1),
            (name: "sessionKey", host: "claude.ai", path: "/", blob: blobSession2, expires: fixedNow + 10_000_000, secure: 1, httponly: 1),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: fixedNow + 10_000_000, secure: 1, httponly: 0)
        ],
        walMode: false
    )

    // 4. Expiry boundary fixtures
    createDatabaseFixture(
        path: "\(dir)/Cookies_exp_zero",
        version: 24,
        lastCompat: 24,
        cookies: [
            (name: "sessionKey", host: ".claude.ai", path: "/", blob: blobSession, expires: 0, secure: 1, httponly: 1),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: 0, secure: 1, httponly: 0)
        ]
    )

    createDatabaseFixture(
        path: "\(dir)/Cookies_exp_exact_now",
        version: 24,
        lastCompat: 24,
        cookies: [
            (name: "sessionKey", host: ".claude.ai", path: "/", blob: blobSession, expires: fixedNow, secure: 1, httponly: 1),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: fixedNow + 10, secure: 1, httponly: 0)
        ]
    )

    createDatabaseFixture(
        path: "\(dir)/Cookies_exp_past",
        version: 24,
        lastCompat: 24,
        cookies: [
            (name: "sessionKey", host: ".claude.ai", path: "/", blob: blobSession, expires: fixedNow - 1, secure: 1, httponly: 1),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: fixedNow + 10, secure: 1, httponly: 0)
        ]
    )

    createDatabaseFixture(
        path: "\(dir)/Cookies_exp_future",
        version: 24,
        lastCompat: 24,
        cookies: [
            (name: "sessionKey", host: ".claude.ai", path: "/", blob: blobSession, expires: fixedNow + 1, secure: 1, httponly: 1),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: fixedNow + 1, secure: 1, httponly: 0)
        ]
    )

    createDatabaseFixture(
        path: "\(dir)/Cookies_exp_neg",
        version: 24,
        lastCompat: 24,
        cookies: [
            (name: "sessionKey", host: ".claude.ai", path: "/", blob: blobSession, expires: -1, secure: 1, httponly: 1),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: fixedNow + 10, secure: 1, httponly: 0)
        ]
    )

    // 5. Insecure & no httponly
    createDatabaseFixture(
        path: "\(dir)/Cookies_insec",
        version: 24,
        lastCompat: 24,
        cookies: [
            (name: "sessionKey", host: ".claude.ai", path: "/", blob: blobSession, expires: fixedNow + 10, secure: 0, httponly: 1),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: fixedNow + 10, secure: 1, httponly: 0)
        ]
    )

    createDatabaseFixture(
        path: "\(dir)/Cookies_no_httponly",
        version: 24,
        lastCompat: 24,
        cookies: [
            (name: "sessionKey", host: ".claude.ai", path: "/", blob: blobSession, expires: fixedNow + 10, secure: 1, httponly: 0),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: fixedNow + 10, secure: 1, httponly: 0)
        ]
    )

    // 6. Missing mandatory
    createDatabaseFixture(
        path: "\(dir)/Cookies_no_session",
        version: 24,
        lastCompat: 24,
        cookies: [
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: fixedNow + 10, secure: 1, httponly: 0)
        ]
    )

    createDatabaseFixture(
        path: "\(dir)/Cookies_no_org",
        version: 24,
        lastCompat: 24,
        cookies: [
            (name: "sessionKey", host: ".claude.ai", path: "/", blob: blobSession, expires: fixedNow + 10, secure: 1, httponly: 1)
        ]
    )

    // 7. Schema 25
    createDatabaseFixture(
        path: "\(dir)/Cookies_schema25",
        version: 25,
        lastCompat: 25,
        cookies: []
    )

    // 8. Payload format
    let badOctetBlob = makeSyntheticBlob(payload: "bad cookie value with spaces", hostKey: ".claude.ai", key: testKey)
    createDatabaseFixture(
        path: "\(dir)/Cookies_bad_octets",
        version: 24,
        lastCompat: 24,
        cookies: [
            (name: "sessionKey", host: ".claude.ai", path: "/", blob: badOctetBlob, expires: fixedNow + 10, secure: 1, httponly: 1),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: fixedNow + 10, secure: 1, httponly: 0)
        ]
    )

    let badUuidBlob = makeSyntheticBlob(payload: "{not-a-canonical-uuid}", hostKey: ".claude.ai", key: testKey)
    createDatabaseFixture(
        path: "\(dir)/Cookies_bad_uuid",
        version: 24,
        lastCompat: 24,
        cookies: [
            (name: "sessionKey", host: ".claude.ai", path: "/", blob: blobSession, expires: fixedNow + 10, secure: 1, httponly: 1),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: badUuidBlob, expires: fixedNow + 10, secure: 1, httponly: 0)
        ]
    )

    // 9. Strict metadata, projection, and column-boundary fixtures.
    copyFixture(in: dir, to: "Cookies_meta_leading_zero")
    executeFixtureSQL(path: "\(dir)/Cookies_meta_leading_zero", sql: "UPDATE meta SET value = '024' WHERE key = 'version';")
    copyFixture(in: dir, to: "Cookies_meta_nul")
    executeFixtureSQL(path: "\(dir)/Cookies_meta_nul", sql: "UPDATE meta SET value = CAST(X'3234006A756E6B' AS TEXT) WHERE key = 'version';")
    createCustomDatabaseFixture(
        path: "\(dir)/Cookies_meta_integer",
        metaSQL: "CREATE TABLE meta (key TEXT PRIMARY KEY, value); INSERT INTO meta VALUES ('version', 24), ('last_compatible_version', 24);",
        cookiesSQL: "CREATE TABLE cookies (name TEXT, host_key TEXT, path TEXT, encrypted_value BLOB, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER);",
        cookies: [
            (name: "sessionKey", host: ".claude.ai", path: "/", blob: blobSession, expires: fixedNow + 10_000_000, secure: 1, httponly: 1),
            (name: "sessionKeyV3", host: ".claude.ai", path: "/", blob: blobV3, expires: fixedNow + 10_000_000, secure: 1, httponly: 1),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: fixedNow + 10_000_000, secure: 1, httponly: 0)
        ]
    )
    copyFixture(in: dir, to: "Cookies_meta_missing")
    executeFixtureSQL(path: "\(dir)/Cookies_meta_missing", sql: "DELETE FROM meta WHERE key = 'last_compatible_version';")
    copyFixture(in: dir, to: "Cookies_meta_duplicate")
    executeFixtureSQL(path: "\(dir)/Cookies_meta_duplicate", sql: "CREATE TABLE meta2 (key TEXT, value TEXT); INSERT INTO meta2 SELECT key, value FROM meta; INSERT INTO meta2 VALUES ('version', '24'); DROP TABLE meta; ALTER TABLE meta2 RENAME TO meta;")

    let metaSQL = "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT); INSERT INTO meta VALUES ('version', '24'), ('last_compatible_version', '24');"
    createCustomDatabaseFixture(
        path: "\(dir)/Cookies_missing_column",
        metaSQL: metaSQL,
        cookiesSQL: "CREATE TABLE cookies (name TEXT, host_key TEXT, path TEXT, encrypted_value BLOB, expires_utc INTEGER, is_secure INTEGER);",
        cookies: []
    )
    copyFixture(in: dir, to: "Cookies_wrong_column_type")
    executeFixtureSQL(path: "\(dir)/Cookies_wrong_column_type", sql: "UPDATE cookies SET is_secure = 'wrong-type' WHERE name = 'sessionKey';")
    createDatabaseFixture(
        path: "\(dir)/Cookies_oversized_blob",
        cookies: [
            (name: "sessionKey", host: ".claude.ai", path: "/", blob: Data(repeating: 0x41, count: 65_537), expires: fixedNow + 10, secure: 1, httponly: 1),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: fixedNow + 10, secure: 1, httponly: 0)
        ]
    )
    copyFixture(in: dir, to: "Cookies_wide_secure")
    executeFixtureSQL(path: "\(dir)/Cookies_wide_secure", sql: "UPDATE cookies SET is_secure = 4294967297 WHERE name = 'sessionKey';")
    copyFixture(in: dir, to: "Cookies_org_httponly_two")
    executeFixtureSQL(path: "\(dir)/Cookies_org_httponly_two", sql: "UPDATE cookies SET is_httponly = 2 WHERE name = 'lastActiveOrg';")

    createCustomDatabaseFixture(
        path: "\(dir)/Cookies_nocase_alias",
        metaSQL: metaSQL,
        cookiesSQL: "CREATE TABLE cookies (name TEXT COLLATE NOCASE, host_key TEXT COLLATE NOCASE, path TEXT, encrypted_value BLOB, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER);",
        cookies: [
            (name: "SESSIONKEY", host: ".claude.ai", path: "/", blob: blobSession, expires: fixedNow + 10, secure: 1, httponly: 1),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: fixedNow + 10, secure: 1, httponly: 0)
        ]
    )
    createCustomDatabaseFixture(
        path: "\(dir)/Cookies_rtrim_path_alias",
        metaSQL: metaSQL,
        cookiesSQL: "CREATE TABLE cookies (name TEXT, host_key TEXT, path TEXT COLLATE RTRIM, encrypted_value BLOB, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER);",
        cookies: [
            (name: "sessionKey", host: ".claude.ai", path: "/ ", blob: blobSession, expires: fixedNow + 10, secure: 1, httponly: 1),
            (name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: fixedNow + 10, secure: 1, httponly: 0)
        ]
    )
    var sixtyFiveRows: [CookieFixture] = []
    for _ in 0..<64 {
        sixtyFiveRows.append((name: "sessionKey", host: ".claude.ai", path: "/", blob: blobSession, expires: fixedNow + 10, secure: 1, httponly: 1))
    }
    sixtyFiveRows.append((name: "lastActiveOrg", host: ".claude.ai", path: "/", blob: blobOrg, expires: fixedNow + 10, secure: 1, httponly: 0))
    createDatabaseFixture(path: "\(dir)/Cookies_65rows", cookies: sixtyFiveRows)

    // 10. Sidecar and ancestor safety fixtures.
    let manager = FileManager.default
    copyFixture(in: dir, to: "Cookies_wal_without_shm")
    try! Data([0x01]).write(to: URL(fileURLWithPath: "\(dir)/Cookies_wal_without_shm-wal"))
    copyFixture(in: dir, to: "Cookies_sidecar_symlink")
    try! manager.createSymbolicLink(atPath: "\(dir)/Cookies_sidecar_symlink-wal", withDestinationPath: "\(dir)/Cookies_main")
    copyFixture(in: dir, to: "Cookies_sidecar_directory")
    try! manager.createDirectory(atPath: "\(dir)/Cookies_sidecar_directory-wal", withIntermediateDirectories: false)
    let ancestorTarget = "\(dir)/ancestor-target"
    try! manager.createDirectory(atPath: ancestorTarget, withIntermediateDirectories: true)
    try! manager.copyItem(atPath: "\(dir)/Cookies_main", toPath: "\(ancestorTarget)/Cookies_main")
    try! manager.createSymbolicLink(atPath: "\(dir)/ancestor-link", withDestinationPath: ancestorTarget)

    // 11. Write test target
    try! Data("INITIAL_SANDBOX_WRITE_TEST_DATA".utf8).write(to: URL(fileURLWithPath: "\(dir)/write_test_target"))
}

// MARK: - Test Suite

final class ClaudeDesktopLocalReaderTests: XCTestCase {
    private var fixtureDir: String!
    private var heldWalWriter: OpaquePointer?
    private let fixedNow: Int64 = 11_644_473_600_000_000 + 1_700_000_000_000_000
    private let testPassword = "synthetic-claude-test-password"

    override func setUpWithError() throws {
        try super.setUpWithError()
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let realTmp = realpath(FileManager.default.temporaryDirectory.path, &buf) != nil
            ? String(cString: buf)
            : FileManager.default.temporaryDirectory.path
        fixtureDir = URL(fileURLWithPath: realTmp).appendingPathComponent("local-test-\(UUID().uuidString)").path
        prepareFixtures(in: fixtureDir, fixedNow: fixedNow, testPassword: testPassword)
        heldWalWriter = beginHeldWalFixture(in: fixtureDir, fixedNow: fixedNow, testPassword: testPassword)
    }

    override func tearDown() {
        if let heldWalWriter {
            sqlite3_close(heldWalWriter)
            self.heldWalWriter = nil
        }
        if let fixtureDir {
            try? FileManager.default.removeItem(atPath: fixtureDir)
        }
        super.tearDown()
    }

    func testCookiesPathDerivation() {
        let defaultPath = defaultClaudeCookiesPath()
        XCTAssertTrue(defaultPath.hasSuffix("Library/Application Support/Claude/Cookies"))
        XCTAssertFalse(defaultPath.isEmpty)
    }

    func testNonMarkHomeFixtureDerivation() {
        let fakeHome = URL(fileURLWithPath: "/Users/alice")
        let derived = defaultClaudeCookiesPath(homeDirectory: fakeHome)
        XCTAssertEqual(derived, "/Users/alice/Library/Application Support/Claude/Cookies")

        let outcome = inspectLocalCookies(
            cookiesPath: derived,
            passwordData: Data("dummy".utf8),
            lstatPath: { path, output in
                if path == derived || path.hasPrefix(derived) {
                    errno = ENOENT
                    return -1
                }
                output.pointee.st_mode = S_IFDIR | 0o700
                output.pointee.st_uid = getuid()
                return 0
            }
        )
        XCTAssertEqual(outcome, .unavailable(reason: "absent"))
    }

    func testRFC6265CookieOctets() {
        XCTAssertTrue(isValidCookieOctets(Data("session-valid-token-12345_abc".utf8)))
        XCTAssertFalse(isValidCookieOctets(Data()))
        XCTAssertFalse(isValidCookieOctets(Data([0x20])))
        XCTAssertFalse(isValidCookieOctets(Data([0x22])))
        XCTAssertFalse(isValidCookieOctets(Data([0x2C])))
        XCTAssertFalse(isValidCookieOctets(Data([0x3B])))
        XCTAssertFalse(isValidCookieOctets(Data([0x5C])))
        XCTAssertFalse(isValidCookieOctets(Data([0x7F])))
        XCTAssertFalse(isValidCookieOctets(Data([0x80])))
    }

    func testCanonicalUUIDPayload() {
        let validUpper = "D74C9D91-1D5E-4B02-A62E-0C79A4621A5D"
        let validLower = "d74c9d91-1d5e-4b02-a62e-0c79a4621a5d"

        let canonicalFromLower = canonicalUUIDPayload(Data(validLower.utf8))
        XCTAssertNotNil(canonicalFromLower)
        XCTAssertEqual(String(data: canonicalFromLower!, encoding: .utf8), validLower)

        let canonicalFromUpper = canonicalUUIDPayload(Data(validUpper.utf8))
        XCTAssertNotNil(canonicalFromUpper)
        XCTAssertEqual(String(data: canonicalFromUpper!, encoding: .utf8), validLower)

        XCTAssertNil(canonicalUUIDPayload(Data("not-a-uuid".utf8)))
        XCTAssertNil(canonicalUUIDPayload(Data(repeating: 0x30, count: 35)))
        XCTAssertNil(canonicalUUIDPayload(Data(repeating: 0x30, count: 37)))
    }

    func testChromiumMicrosecondsConversion() {
        let zero = chromiumMicroseconds(forUnixSeconds: 0)
        XCTAssertEqual(zero, 11_644_473_600_000_000)

        XCTAssertNil(chromiumMicroseconds(forUnixSeconds: Double.nan))
        XCTAssertNil(chromiumMicroseconds(forUnixSeconds: Double.infinity))
    }

    func testChromiumEpochVectorAndBoundaries() {
        XCTAssertEqual(chromiumMicroseconds(forUnixSeconds: 0), 11_644_473_600_000_000)
        XCTAssertEqual(chromiumMicroseconds(forUnixSeconds: -0.000001), 11_644_473_599_999_999)
        XCTAssertEqual(chromiumMicroseconds(forUnixSeconds: 0.000001), 11_644_473_600_000_001)
        XCTAssertNil(chromiumMicroseconds(forUnixSeconds: .infinity))
        XCTAssertNil(chromiumMicroseconds(forUnixSeconds: 9_211_727_563_254.775))
    }

    func testPredecryptPasswordRejections() {
        let resEmpty = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_main", passwordData: Data())
        XCTAssertEqual(resEmpty, .unavailable(reason: "invalid_password_data"))

        let resOver1024 = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_main", passwordData: Data(repeating: 0x41, count: 1025))
        XCTAssertEqual(resOver1024, .unavailable(reason: "invalid_password_data"))

        let resBadUtf8 = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_main", passwordData: Data([0xFF, 0xFE, 0xFD]))
        XCTAssertEqual(resBadUtf8, .unavailable(reason: "invalid_password_data"))
    }

    func testParentMetadataRejections() {
        let resParentNotOwned = inspectLocalCookies(cookiesPath: "/etc/Cookies_fake", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resParentNotOwned, .unavailable(reason: "unsafe_parent_metadata"))

        let resParentNotDir = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/write_test_target/Cookies_fake", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resParentNotDir, .unavailable(reason: "unsafe_parent_metadata"))
    }

    func testSafeParentChainRejections() {
        let relOutcome = inspectLocalCookies(
            cookiesPath: "relative/path/Cookies",
            passwordData: Data("password".utf8)
        )
        XCTAssertEqual(relOutcome, .unavailable(reason: "unsafe_parent_metadata"))

        let traversalOutcome = inspectLocalCookies(
            cookiesPath: "/Users/test/../Cookies",
            passwordData: Data("password".utf8)
        )
        XCTAssertEqual(traversalOutcome, .unavailable(reason: "unsafe_parent_metadata"))
    }

    func testValidMainOnlyFixtureSucceeds() {
        let resMain = inspectLocalCookies(
            cookiesPath: "\(fixtureDir!)/Cookies_main",
            passwordData: Data(testPassword.utf8),
            currentTimeChromiumMicroseconds: fixedNow
        )
        XCTAssertEqual(resMain, .success(
            schema: SchemaSummary(version: 24, lastCompatibleVersion: 24),
            cookies: [
                "sessionKey": CookieSummary(count: 1, valid: true),
                "sessionKeyV2": CookieSummary(count: 0, valid: false),
                "sessionKeyV3": CookieSummary(count: 1, valid: true),
                "lastActiveOrg": CookieSummary(count: 1, valid: true)
            ]
        ))
    }

    func testValidActiveWalFixtureSucceeds() {
        let resWal = inspectLocalCookies(
            cookiesPath: "\(fixtureDir!)/Cookies_wal",
            passwordData: Data(testPassword.utf8),
            currentTimeChromiumMicroseconds: fixedNow
        )
        XCTAssertEqual(resWal, .success(
            schema: SchemaSummary(version: 24, lastCompatibleVersion: 24),
            cookies: [
                "sessionKey": CookieSummary(count: 1, valid: true),
                "sessionKeyV2": CookieSummary(count: 0, valid: false),
                "sessionKeyV3": CookieSummary(count: 1, valid: true),
                "lastActiveOrg": CookieSummary(count: 1, valid: true)
            ]
        ))
    }

    func testDuplicateApplicableCookieRejection() {
        let resDup = inspectLocalCookies(
            cookiesPath: "\(fixtureDir!)/Cookies_dup",
            passwordData: Data(testPassword.utf8),
            currentTimeChromiumMicroseconds: fixedNow
        )
        XCTAssertEqual(resDup, .unavailable(reason: "duplicate_applicable_cookie"))
    }

    func testExpiryBoundaryConditions() {
        let resExpZero = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_exp_zero", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertTrue(resExpZero.isSuccess)

        let resExpExactNow = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_exp_exact_now", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resExpExactNow, .unavailable(reason: "expired"))

        let resExpPast = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_exp_past", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resExpPast, .unavailable(reason: "expired"))

        let resExpFuture = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_exp_future", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertTrue(resExpFuture.isSuccess)

        let resExpNeg = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_exp_neg", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resExpNeg, .unavailable(reason: "invalid_expiry"))
    }

    func testInsecureAndMissingHttpOnlyRejections() {
        let resInsec = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_insec", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resInsec, .unavailable(reason: "insecure_cookie"))

        let resNoHttpOnly = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_no_httponly", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resNoHttpOnly, .unavailable(reason: "httponly_required"))
    }

    func testMissingMandatoryCookiesRejections() {
        let resNoSession = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_no_session", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resNoSession, .unavailable(reason: "missing_session_key"))

        let resNoOrg = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_no_org", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resNoOrg, .unavailable(reason: "missing_last_active_org"))
    }

    func testUnsupportedSchemaVersionRejection() {
        let resSchema25 = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_schema25", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resSchema25, .unavailable(reason: "schema_version_unsupported"))
    }

    func testPayloadFormatValidationRejections() {
        let resBadOctet = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_bad_octets", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resBadOctet, .unavailable(reason: "invalid_cookie_octets"))

        let resBadUuid = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_bad_uuid", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resBadUuid, .unavailable(reason: "invalid_last_active_org"))
    }

    func testTerminalSQLiteResultRequiredAfterSufficientRows() {
        func terminalErrorStep(forColumnCount columnCount: Int32) -> SQLiteStepFn {
            { statement in
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE, sqlite3_column_count(statement) == columnCount {
                    return SQLITE_IOERR
                }
                return result
            }
        }
        let resMetaTerminal = inspectLocalCookies(
            cookiesPath: "\(fixtureDir!)/Cookies_main",
            passwordData: Data(testPassword.utf8),
            currentTimeChromiumMicroseconds: fixedNow,
            sqliteStep: terminalErrorStep(forColumnCount: 7)
        )
        XCTAssertEqual(resMetaTerminal, .unavailable(reason: "metadata_read_failed", sqliteCode: SQLITE_IOERR))

        let resCookieTerminal = inspectLocalCookies(
            cookiesPath: "\(fixtureDir!)/Cookies_main",
            passwordData: Data(testPassword.utf8),
            currentTimeChromiumMicroseconds: fixedNow,
            sqliteStep: terminalErrorStep(forColumnCount: 9)
        )
        XCTAssertEqual(resCookieTerminal, .unavailable(reason: "cookie_read_failed", sqliteCode: SQLITE_IOERR))
    }

    func testStrictMetadataSQLiteTypeAndByteBoundaryFixtures() {
        let resLeadingZero = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_meta_leading_zero", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resLeadingZero, .unavailable(reason: "invalid_schema_metadata"))

        let resMetaNul = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_meta_nul", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resMetaNul, .unavailable(reason: "invalid_schema_metadata"))

        let integerMetadataStorageVerified = integerMetadataFixtureStorageIsVerified(path: "\(fixtureDir!)/Cookies_meta_integer")
        XCTAssertTrue(integerMetadataStorageVerified)

        let resMetaInteger = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_meta_integer", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertTrue(resMetaInteger.isSuccess)

        let resMetaMissing = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_meta_missing", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resMetaMissing, .unavailable(reason: "schema_missing"))

        let resMetaDuplicate = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_meta_duplicate", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resMetaDuplicate, .unavailable(reason: "invalid_schema_metadata"))

        let resMissingColumn = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_missing_column", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resMissingColumn, .unavailable(reason: "schema_projection_unavailable", sqliteCode: SQLITE_ERROR))

        let resWrongColumnType = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_wrong_column_type", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resWrongColumnType, .unavailable(reason: "invalid_column_type"))

        let resOversizedBlob = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_oversized_blob", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resOversizedBlob, .unavailable(reason: "blob_size_exceeded"))

        let resWideSecure = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_wide_secure", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resWideSecure, .unavailable(reason: "invalid_cookie_flags"))

        let resOrgHttpOnlyTwo = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_org_httponly_two", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resOrgHttpOnlyTwo, .unavailable(reason: "invalid_cookie_flags"))

        let resNoCaseAlias = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_nocase_alias", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resNoCaseAlias, .unavailable(reason: "invalid_cookie_identity"))

        let resRtrimPathAlias = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_rtrim_path_alias", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resRtrimPathAlias, .unavailable(reason: "invalid_cookie_identity"))

        let res65Rows = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_65rows", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(res65Rows, .unavailable(reason: "duplicate_applicable_cookie"))
    }

    func testParentSidecarAndPostReadIdentityProtections() {
        let resWalWithoutShm = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_wal_without_shm", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resWalWithoutShm, .unavailable(reason: "wal_without_shm"))

        let resSymlinkSidecar = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_sidecar_symlink", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resSymlinkSidecar, .unavailable(reason: "unsafe_file_metadata"))

        let resDirectorySidecar = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_sidecar_directory", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resDirectorySidecar, .unavailable(reason: "unsafe_file_metadata"))

        let resAncestorSymlink = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/ancestor-link/Cookies_main", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resAncestorSymlink, .unavailable(reason: "unsafe_parent_metadata"))

        final class IdentityRaceState {
            var afterRead = false
        }
        let identityRaceState = IdentityRaceState()
        let raceLstat: LstatPathFn = { [fixtureDir] path, output in
            if identityRaceState.afterRead, path == "\(fixtureDir!)/Cookies_main-wal" {
                return lstat("\(fixtureDir!)/Cookies_main", output)
            }
            return lstat(path, output)
        }
        let resAbsentSidecarAppears = inspectLocalCookies(
            cookiesPath: "\(fixtureDir!)/Cookies_main",
            passwordData: Data(testPassword.utf8),
            currentTimeChromiumMicroseconds: fixedNow,
            lstatPath: raceLstat,
            beforeAfterIdentityCheck: { identityRaceState.afterRead = true }
        )
        XCTAssertEqual(resAbsentSidecarAppears, .unavailable(reason: "file_identity_changed"))

        let errorLstat: LstatPathFn = { [fixtureDir] path, output in
            if path == "\(fixtureDir!)/Cookies_main-wal" {
                errno = EACCES
                return -1
            }
            return lstat(path, output)
        }
        let resNonENOENT = inspectLocalCookies(
            cookiesPath: "\(fixtureDir!)/Cookies_main",
            passwordData: Data(testPassword.utf8),
            currentTimeChromiumMicroseconds: fixedNow,
            lstatPath: errorLstat
        )
        XCTAssertEqual(resNonENOENT, .unavailable(reason: "unsafe_file_metadata"))
    }

    func testActiveWalSidecarsPresentAndMainOnlyFails() {
        let walPath = "\(fixtureDir!)/Cookies_wal"
        XCTAssertTrue(FileManager.default.fileExists(atPath: walPath + "-wal"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: walPath + "-shm"))

        let resWalMainOnly = inspectLocalCookies(cookiesPath: "\(fixtureDir!)/Cookies_wal_main_only", passwordData: Data(testPassword.utf8), currentTimeChromiumMicroseconds: fixedNow)
        XCTAssertEqual(resWalMainOnly, .unavailable(reason: "missing_session_key"))
    }

    func testValidateLocalStoreOutcomes() {
        let fakeSuccessQuery: KeychainQueryFn = { [testPassword] _, itemPtr in
            itemPtr?.pointee = Data(testPassword.utf8) as CFTypeRef
            return errSecSuccess
        }
        let fakeGetOk: GetInteractionFn = { ptr in
            ptr.pointee = DarwinBoolean(true)
            return errSecSuccess
        }
        let fakeSetOk: SetInteractionFn = { _ in errSecSuccess }
        let fakeResolverOk: SymbolResolverFn = { "kSecUseAuthenticationUIFail" as CFString }
        let fakeHandlerOk: HandlerInstallerFn = { true }

        // Success on accessible and valid cookies
        let resSuccess = validateLocalStore(
            cookiesPath: "\(fixtureDir!)/Cookies_main",
            currentTimeChromiumMicroseconds: fixedNow,
            queryFn: fakeSuccessQuery,
            getInteractionFn: fakeGetOk,
            setInteractionFn: fakeSetOk,
            symbolResolver: fakeResolverOk,
            handlerInstaller: fakeHandlerOk
        )
        XCTAssertTrue(resSuccess.isSuccess)
        XCTAssertEqual(resSuccess.accessOutcome.token, "accessible")
        XCTAssertTrue(resSuccess.localOutcome.isSuccess)

        // Accessible but local store missing/absent
        let resAbsent = validateLocalStore(
            cookiesPath: "\(fixtureDir!)/Cookies_absent",
            currentTimeChromiumMicroseconds: fixedNow,
            queryFn: fakeSuccessQuery,
            getInteractionFn: fakeGetOk,
            setInteractionFn: fakeSetOk,
            symbolResolver: fakeResolverOk,
            handlerInstaller: fakeHandlerOk
        )
        XCTAssertFalse(resAbsent.isSuccess)
        XCTAssertEqual(resAbsent.accessOutcome.token, "accessible")
        XCTAssertEqual(resAbsent.localOutcome, .unavailable(reason: "absent"))

        // Restore failure overrides local success
        let setCount = AtomicCounter()
        let failOnRestoreSet: SetInteractionFn = { _ in
            setCount.increment()
            if setCount.value == 2 {
                return errSecInternalComponent
            }
            return errSecSuccess
        }
        let resRestoreFail = validateLocalStore(
            cookiesPath: "\(fixtureDir!)/Cookies_main",
            currentTimeChromiumMicroseconds: fixedNow,
            queryFn: fakeSuccessQuery,
            getInteractionFn: fakeGetOk,
            setInteractionFn: failOnRestoreSet,
            symbolResolver: fakeResolverOk,
            handlerInstaller: fakeHandlerOk
        )
        XCTAssertFalse(resRestoreFail.isSuccess)
        XCTAssertEqual(resRestoreFail.accessOutcome.token, "interaction-restore-failed")

        // Keychain query failure returns notAttempted for local
        let failQuery: KeychainQueryFn = { _, _ in errSecItemNotFound }
        let resKeychainFail = validateLocalStore(
            cookiesPath: "\(fixtureDir!)/Cookies_main",
            currentTimeChromiumMicroseconds: fixedNow,
            queryFn: failQuery,
            getInteractionFn: fakeGetOk,
            setInteractionFn: fakeSetOk,
            symbolResolver: fakeResolverOk,
            handlerInstaller: fakeHandlerOk
        )
        XCTAssertFalse(resKeychainFail.isSuccess)
        XCTAssertEqual(resKeychainFail.accessOutcome.token, "missing")
        XCTAssertEqual(resKeychainFail.localOutcome, .notAttempted)
    }
}
