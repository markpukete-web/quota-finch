import Darwin
import Foundation
import SQLite3
import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class AntigravityTokenLogTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AntigravityTokenLogTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        while true {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 {
                byte |= 0x80
            }
            out.append(byte)
            if v == 0 { break }
        }
        return out
    }

    private func encodeVarintField(_ number: Int, _ value: UInt64) -> Data {
        encodeVarint(UInt64((number << 3) | 0)) + encodeVarint(value)
    }

    private func encodeBytesField(_ number: Int, _ payload: Data) -> Data {
        encodeVarint(UInt64((number << 3) | 2)) + encodeVarint(UInt64(payload.count)) + payload
    }

    private func encodeStringField(_ number: Int, _ text: String) -> Data {
        encodeBytesField(number, Data(text.utf8))
    }

    private func encodeTimestamp(_ seconds: UInt64) -> Data {
        encodeVarintField(1, seconds)
    }

    private func encodeUsage(
        input: UInt64 = 0,
        output: UInt64 = 0,
        cacheWrite: UInt64 = 0,
        cacheRead: UInt64 = 0,
        responseID: String? = nil
    ) -> Data {
        var data = Data()
        if input != 0 { data += encodeVarintField(2, input) }
        if output != 0 { data += encodeVarintField(3, output) }
        if cacheWrite != 0 { data += encodeVarintField(4, cacheWrite) }
        if cacheRead != 0 { data += encodeVarintField(5, cacheRead) }
        if let responseID { data += encodeStringField(11, responseID) }
        return data
    }

    private func encodeGenMetadataData(
        usage: Data,
        ownTimestampSeconds: UInt64? = nil
    ) -> Data {
        var chatModel = encodeBytesField(4, usage)
        if let seconds = ownTimestampSeconds {
            let field4 = encodeBytesField(4, encodeTimestamp(seconds))
            chatModel += encodeBytesField(9, field4)
        }
        return encodeBytesField(1, chatModel)
    }

    private func encodeStepMetadata(
        timestampSeconds: UInt64? = nil,
        responseID: String? = nil,
        genIndex: UInt64? = nil
    ) -> Data {
        var data = Data()
        if let seconds = timestampSeconds {
            data += encodeBytesField(1, encodeTimestamp(seconds))
        }
        if let responseID {
            data += encodeBytesField(9, encodeStringField(11, responseID))
        }
        if let genIndex {
            data += encodeBytesField(20, encodeVarintField(3, genIndex))
        }
        return data
    }

    private func openSQLite(at url: URL) throws -> OpaquePointer {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard rc == SQLITE_OK, let handle = db else {
            if let db { sqlite3_close(db) }
            throw NSError(domain: "SQLiteTest", code: Int(rc))
        }
        return handle
    }

    private func execSQL(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if let errMsg { sqlite3_free(errMsg) }
        guard rc == SQLITE_OK else {
            throw NSError(domain: "SQLiteTest", code: Int(rc))
        }
    }

    private func insertStep(_ db: OpaquePointer, idx: Int64, metadata: Data?) throws {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, "INSERT INTO steps(idx, metadata) VALUES (?, ?)", -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else { throw NSError(domain: "SQLiteTest", code: Int(rc)) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, idx)
        if let metadata {
            metadata.withUnsafeBytes { raw in
                _ = sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(metadata.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
        } else {
            sqlite3_bind_null(stmt, 2)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw NSError(domain: "SQLiteTest", code: Int(sqlite3_errcode(db))) }
    }

    private func insertGenMetadata(_ db: OpaquePointer, idx: Int64, data: Data?) throws {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, "INSERT INTO gen_metadata(idx, data) VALUES (?, ?)", -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else { throw NSError(domain: "SQLiteTest", code: Int(rc)) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, idx)
        if let data {
            data.withUnsafeBytes { raw in
                _ = sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(data.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
        } else {
            sqlite3_bind_null(stmt, 2)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw NSError(domain: "SQLiteTest", code: Int(sqlite3_errcode(db))) }
    }

    /// Apple's SQLite keeps an empty -wal after the last close, where agy's removes it. With every row in the database,
    /// removing the empty -wal and the -shm leaves the file as agy leaves it.
    private func removeWALFiles(_ dbURL: URL) throws {
        let wal = dbURL.path + "-wal"
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: wal)[.size] as? Int, 0)
        try FileManager.default.removeItem(atPath: wal)
        try? FileManager.default.removeItem(atPath: dbURL.path + "-shm")
    }

    private func makeSchemaDB(
        at url: URL,
        walMode: Bool = false,
        populate: (OpaquePointer) throws -> Void
    ) throws {
        let db = try openSQLite(at: url)
        defer { sqlite3_close(db) }
        if walMode {
            try execSQL(db, "PRAGMA journal_mode=WAL;")
            try execSQL(db, "PRAGMA wal_autocheckpoint=0;")
        }
        try execSQL(db, "CREATE TABLE steps(idx INTEGER, metadata BLOB);")
        try execSQL(db, "CREATE TABLE gen_metadata(idx INTEGER, data BLOB);")
        try populate(db)
    }

    func testRowDatedByOwnTimestamp() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL) { db in
            let row = encodeGenMetadataData(
                usage: encodeUsage(input: 10, output: 20),
                ownTimestampSeconds: 1_700_000_123
            )
            try insertGenMetadata(db, idx: 1, data: row)
        }

        let result = try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))
        XCTAssertTrue(result.undated.isEmpty)
        XCTAssertEqual(result.rows, [
            DatedCounts(
                at: Date(timeIntervalSince1970: 1_700_000_123),
                counts: TokenCounts(input: 10, output: 20)
            )
        ])
    }

    /// agy leaves every database in WAL mode with no -wal once it closes it: all 216 on Mark's Mac on 13 Nov. The
    /// system SQLite cannot open such a copy read-only (error 14). The synthetic comparison found it at the Task 7 gate.
    func testWALModeDatabaseWithNoWALFileIsRead() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL, walMode: true) { db in
            let row = encodeGenMetadataData(usage: encodeUsage(input: 10, output: 20), ownTimestampSeconds: 1_700_000_123)
            try insertGenMetadata(db, idx: 1, data: row)
        }
        try removeWALFiles(dbURL)

        let result = try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))
        XCTAssertEqual(result.rows, [
            DatedCounts(at: Date(timeIntervalSince1970: 1_700_000_123), counts: TokenCounts(input: 10, output: 20))
        ])
    }

    func testRowDatedByResponseIDJoin() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL) { db in
            try insertStep(db, idx: 0, metadata: encodeStepMetadata(timestampSeconds: 1_700_000_500, responseID: "resp_join", genIndex: 99))
            let row = encodeGenMetadataData(usage: encodeUsage(input: 7, responseID: "resp_join"))
            try insertGenMetadata(db, idx: 1, data: row)
        }

        let result = try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))
        XCTAssertEqual(result.rows, [
            DatedCounts(at: Date(timeIntervalSince1970: 1_700_000_500), counts: TokenCounts(input: 7))
        ])
    }

    func testResponseIDOnTwoStepsFallsBackToGenIndex() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL) { db in
            try insertStep(db, idx: 0, metadata: encodeStepMetadata(timestampSeconds: 1_700_000_100, responseID: "dup_resp"))
            try insertStep(db, idx: 1, metadata: encodeStepMetadata(timestampSeconds: nil, responseID: "dup_resp"))
            try insertStep(db, idx: 2, metadata: encodeStepMetadata(timestampSeconds: 1_700_000_200, genIndex: 42))
            let row = encodeGenMetadataData(usage: encodeUsage(output: 15, responseID: "dup_resp"))
            try insertGenMetadata(db, idx: 42, data: row)
        }

        let result = try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))
        XCTAssertEqual(result.rows, [
            DatedCounts(at: Date(timeIntervalSince1970: 1_700_000_200), counts: TokenCounts(output: 15))
        ])
    }

    func testRowDatedByGenIndexWithoutResponseID() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL) { db in
            try insertStep(db, idx: 0, metadata: encodeStepMetadata(timestampSeconds: 1_700_000_333, genIndex: 7))
            let row = encodeGenMetadataData(usage: encodeUsage(cacheRead: 19))
            try insertGenMetadata(db, idx: 7, data: row)
        }

        let result = try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))
        XCTAssertEqual(result.rows, [
            DatedCounts(at: Date(timeIntervalSince1970: 1_700_000_333), counts: TokenCounts(cacheRead: 19))
        ])
    }

    func testGenIndexOnTwoTimedStepsIsUndated() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL) { db in
            try insertStep(db, idx: 0, metadata: encodeStepMetadata(timestampSeconds: 1_700_000_111, genIndex: 7))
            try insertStep(db, idx: 1, metadata: encodeStepMetadata(timestampSeconds: 1_700_000_222, genIndex: 7))
            let row = encodeGenMetadataData(usage: encodeUsage(input: 4, output: 5))
            try insertGenMetadata(db, idx: 7, data: row)
        }

        let result = try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))
        XCTAssertTrue(result.rows.isEmpty)
        XCTAssertEqual(result.undated, [TokenCounts(input: 4, output: 5)])
    }

    func testUndatedRowIsKeptUndated() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL) { db in
            let row = encodeGenMetadataData(usage: encodeUsage(input: 5, output: 6))
            try insertGenMetadata(db, idx: 1, data: row)
        }

        let result = try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))
        XCTAssertTrue(result.rows.isEmpty)
        XCTAssertEqual(result.undated.count, 1)
        XCTAssertEqual(result.undated[0].total, 11)
    }

    func testMissingCountsAreZero() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL) { db in
            let usage = encodeVarintField(3, 9)
            let row = encodeGenMetadataData(usage: usage, ownTimestampSeconds: 1_700_000_000)
            try insertGenMetadata(db, idx: 1, data: row)
        }

        let result = try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))
        XCTAssertEqual(result.rows.first?.counts, TokenCounts(input: 0, cacheWrite: 0, cacheRead: 0, output: 9, unsplit: 0))
    }

    func testKindsMapToCounts() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL) { db in
            let row = encodeGenMetadataData(
                usage: encodeUsage(input: 1, output: 2, cacheWrite: 4, cacheRead: 8),
                ownTimestampSeconds: 1_700_000_000
            )
            try insertGenMetadata(db, idx: 1, data: row)
        }

        let result = try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))
        XCTAssertEqual(result.rows.first?.counts, TokenCounts(input: 1, cacheWrite: 4, cacheRead: 8, output: 2, unsplit: 0))
    }

    func testMalformedBlobThrowsRow() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL) { db in
            // Field 1 length-delimited claiming 10 bytes when only 1 byte follows.
            let bad = Data([0x0A, 0x0A, 0x00])
            try insertGenMetadata(db, idx: 9, data: bad)
        }

        XCTAssertThrowsError(try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))) { error in
            guard case let .row(table, index, _) = error as? AntigravityTokenError else {
                return XCTFail("Expected .row error, got \(error)")
            }
            XCTAssertEqual(table, "gen_metadata")
            XCTAssertEqual(index, 9)
        }
    }

    func testRowWithoutUsageThrows() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL) { db in
            // Chat model with field 9 only, no field 4 usage.
            let chatModel = encodeBytesField(9, encodeBytesField(4, encodeTimestamp(1_700_000_000)))
            let data = encodeBytesField(1, chatModel)
            try insertGenMetadata(db, idx: 3, data: data)
        }

        XCTAssertThrowsError(try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))) { error in
            guard case .row(table: "gen_metadata", index: 3, _) = error as? AntigravityTokenError else {
                return XCTFail("Expected .row error, got \(error)")
            }
        }
    }

    func testCountWithWrongWireTypeThrows() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL) { db in
            let badUsage = encodeBytesField(2, Data([0x01]))
            let data = encodeGenMetadataData(usage: badUsage, ownTimestampSeconds: 1_700_000_000)
            try insertGenMetadata(db, idx: 4, data: data)
        }

        XCTAssertThrowsError(try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))) { error in
            guard case .row(table: "gen_metadata", index: 4, _) = error as? AntigravityTokenError else {
                return XCTFail("Expected .row error, got \(error)")
            }
        }
    }

    /// A bytes field the rules read must be bytes and appear once (plan Task 5). The reason names the rule that broke
    /// (gate rows T5-bytes-wire-type and T5-bytes-repeat, 13 Nov).
    func testBytesFieldRulesThrowTheirOwnReason() throws {
        let row = encodeGenMetadataData(usage: encodeUsage(input: 1), ownTimestampSeconds: 1_700_000_000)
        let cases: [(data: Data, reason: String)] = [
            (encodeVarintField(1, 5), "field 1 has wrong wire type"),
            (row + row, "field 1 repeated"),
        ]
        for entry in cases {
            let root = try makeTempDir()
            let dbURL = root.appendingPathComponent("conv.db")
            try makeSchemaDB(at: dbURL) { db in try insertGenMetadata(db, idx: 1, data: entry.data) }
            XCTAssertThrowsError(try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))) { error in
                XCTAssertEqual(error as? AntigravityTokenError, .row(table: "gen_metadata", index: 1, reason: entry.reason))
            }
        }
    }

    func testRepeatedCountThrows() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL) { db in
            let badUsage = encodeVarintField(3, 1) + encodeVarintField(3, 2)
            let data = encodeGenMetadataData(usage: badUsage, ownTimestampSeconds: 1_700_000_000)
            try insertGenMetadata(db, idx: 5, data: data)
        }

        XCTAssertThrowsError(try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))) { error in
            guard case .row(table: "gen_metadata", index: 5, _) = error as? AntigravityTokenError else {
                return XCTFail("Expected .row error, got \(error)")
            }
        }
    }

    func testCountAboveLimitThrows() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL) { db in
            let badUsage = encodeVarintField(2, UInt64(UInt32.max) + 1)
            let data = encodeGenMetadataData(usage: badUsage, ownTimestampSeconds: 1_700_000_000)
            try insertGenMetadata(db, idx: 6, data: data)
        }

        XCTAssertThrowsError(try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))) { error in
            guard case .row(table: "gen_metadata", index: 6, _) = error as? AntigravityTokenError else {
                return XCTFail("Expected .row error, got \(error)")
            }
        }
    }

    func testNullMetadataThrows() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL) { db in
            try insertStep(db, idx: 12, metadata: nil)
        }

        XCTAssertThrowsError(try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))) { error in
            guard case .row(table: "steps", index: 12, _) = error as? AntigravityTokenError else {
                return XCTFail("Expected .row(steps) error, got \(error)")
            }
        }
    }

    func testReadLeavesSourceFolderUnchanged() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        try makeSchemaDB(at: dbURL, walMode: true) { db in
            try insertGenMetadata(
                db,
                idx: 1,
                data: encodeGenMetadataData(usage: encodeUsage(input: 3), ownTimestampSeconds: 1_700_000_000)
            )
        }
        // In agy's state an open of this file, rather than the private copy, makes a -wal and a -shm here. A plain
        // journal file made none, so the test passed with the copy skipped (gate row T5-reads-a-copy, 13 Nov).
        try removeWALFiles(dbURL)

        let snapshot: () throws -> [(String, Int?, Date?)] = {
            // The folder's own time also catches a file made and removed during the read.
            let folderTime = try FileManager.default.attributesOfItem(atPath: root.path)[.modificationDate] as? Date
            let urls = try FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
            )
            return try [(".", nil, folderTime)] + urls.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { url in
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                return (url.lastPathComponent, values.fileSize, values.contentModificationDate)
            }
        }

        let before = try snapshot()
        XCTAssertEqual(before.map(\.0), [".", "conv.db"])
        _ = try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))
        let after = try snapshot()

        XCTAssertEqual(before.count, after.count)
        for (b, a) in zip(before, after) {
            XCTAssertEqual(b.0, a.0)
            XCTAssertEqual(b.1, a.1)
            XCTAssertEqual(b.2, a.2)
        }
    }

    func testRowsOnlyInWALAreCounted() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        let db = try openSQLite(at: dbURL)
        defer { sqlite3_close(db) }
        try execSQL(db, "PRAGMA journal_mode=WAL;")
        try execSQL(db, "PRAGMA wal_autocheckpoint=0;")
        try execSQL(db, "CREATE TABLE steps(idx INTEGER, metadata BLOB);")
        try execSQL(db, "CREATE TABLE gen_metadata(idx INTEGER, data BLOB);")
        try insertGenMetadata(
            db,
            idx: 1,
            data: encodeGenMetadataData(usage: encodeUsage(input: 42), ownTimestampSeconds: 1_700_000_000)
        )

        let result = try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))
        XCTAssertEqual(result.rows.map(\.counts.total), [42])
    }

    func testCheckpointDuringCopyIsCaught() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        let db = try openSQLite(at: dbURL)
        defer { sqlite3_close(db) }
        try execSQL(db, "PRAGMA journal_mode=WAL;")
        try execSQL(db, "PRAGMA wal_autocheckpoint=0;")
        try execSQL(db, "CREATE TABLE steps(idx INTEGER, metadata BLOB);")
        try execSQL(db, "CREATE TABLE gen_metadata(idx INTEGER, data BLOB);")
        try insertGenMetadata(
            db,
            idx: 1,
            data: encodeGenMetadataData(usage: encodeUsage(input: 10), ownTimestampSeconds: 1_700_000_001)
        )

        var attempts = 0
        let result = try AntigravityTokenLog.read(
            database: TokenFile(url: dbURL, root: root),
            afterDatabaseCopy: {},
            afterCopy: {
                attempts += 1
                if attempts == 1 {
                    try insertGenMetadata(
                        db,
                        idx: 2,
                        data: encodeGenMetadataData(usage: encodeUsage(input: 20), ownTimestampSeconds: 1_700_000_002)
                    )
                    try execSQL(db, "PRAGMA wal_checkpoint(TRUNCATE);")
                }
            }
        )
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(result.rows.reduce(0) { $0 + $1.counts.total }, 30)
    }

    func testSourceChangingEveryAttemptThrows() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        let db = try openSQLite(at: dbURL)
        defer { sqlite3_close(db) }
        try execSQL(db, "PRAGMA journal_mode=WAL;")
        try execSQL(db, "PRAGMA wal_autocheckpoint=0;")
        try execSQL(db, "CREATE TABLE steps(idx INTEGER, metadata BLOB);")
        try execSQL(db, "CREATE TABLE gen_metadata(idx INTEGER, data BLOB);")

        // The private folders go in a folder of this test's own, so only this read's folders can be left in it.
        let privateParent = try makeTempDir()
        var nextIdx: Int64 = 1
        XCTAssertThrowsError(try AntigravityTokenLog.read(
            database: TokenFile(url: dbURL, root: root),
            afterDatabaseCopy: {},
            afterCopy: {
                try insertGenMetadata(
                    db,
                    idx: nextIdx,
                    data: encodeGenMetadataData(usage: encodeUsage(input: 5), ownTimestampSeconds: 1_700_000_000)
                )
                nextIdx += 1
            },
            privateParent: privateParent
        )) { error in
            XCTAssertEqual(error as? AntigravityTokenError, .changedDuringCopy)
        }

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: privateParent.path), [])
    }

    func testWALRemovedBetweenCopiesRetries() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("conv.db")
        var db: OpaquePointer? = try openSQLite(at: dbURL)
        defer { if let db { sqlite3_close(db) } }
        try execSQL(db!, "PRAGMA journal_mode=WAL;")
        try execSQL(db!, "PRAGMA wal_autocheckpoint=0;")
        try execSQL(db!, "CREATE TABLE steps(idx INTEGER, metadata BLOB);")
        try execSQL(db!, "CREATE TABLE gen_metadata(idx INTEGER, data BLOB);")
        try insertGenMetadata(
            db!,
            idx: 1,
            data: encodeGenMetadataData(usage: encodeUsage(input: 77), ownTimestampSeconds: 1_700_000_000)
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: dbURL.path + "-wal"))

        var attempts = 0
        let result = try AntigravityTokenLog.read(
            database: TokenFile(url: dbURL, root: root),
            afterDatabaseCopy: {
                attempts += 1
                // agy's SQLite removes -wal when it closes. Apple's keeps it empty, which changed the -wal's size
                // instead and retried by the other path (gate row T5-wal-retry, 13 Nov).
                if attempts == 1, let handle = db {
                    sqlite3_close(handle)
                    db = nil
                    try? self.removeWALFiles(dbURL)
                }
            },
            afterCopy: {}
        )
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(result.rows.map(\.counts.total), [77])
    }

    func testMissingDatabaseThrowsGone() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("gone.db")

        XCTAssertThrowsError(try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))) { error in
            XCTAssertEqual(error as? AntigravityTokenError, .databaseGone)
        }
    }

    func testLinkedDatabaseIsUnsafe() throws {
        let sandbox = try makeTempDir()
        let root = sandbox.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let real = sandbox.appendingPathComponent("real.db")
        try makeSchemaDB(at: real) { _ in }
        let link = root.appendingPathComponent("x.db")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        XCTAssertThrowsError(try AntigravityTokenLog.read(database: TokenFile(url: link, root: root))) { error in
            guard case .unsafeFile = error as? AntigravityTokenError else {
                return XCTFail("Expected .unsafeFile, got \(error)")
            }
        }
    }

    func testPrivateFolderRemoved() throws {
        let root = try makeTempDir()
        let okURL = root.appendingPathComponent("ok.db")
        try makeSchemaDB(at: okURL) { db in
            try insertGenMetadata(
                db,
                idx: 1,
                data: encodeGenMetadataData(usage: encodeUsage(input: 1), ownTimestampSeconds: 1_700_000_000)
            )
        }
        // The private folders go in a folder of this test's own, so only these reads' folders can be left in it.
        let privateParent = try makeTempDir()
        _ = try AntigravityTokenLog.read(database: TokenFile(url: okURL, root: root), afterDatabaseCopy: {},
                                         afterCopy: {}, privateParent: privateParent)

        let badURL = root.appendingPathComponent("bad.db")
        let badDB = try openSQLite(at: badURL)
        sqlite3_close(badDB)
        XCTAssertThrowsError(try AntigravityTokenLog.read(database: TokenFile(url: badURL, root: root),
                                                          afterDatabaseCopy: {}, afterCopy: {},
                                                          privateParent: privateParent))

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: privateParent.path), [])
    }

    func testMissingTableThrowsSQLite() throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("notables.db")
        let db = try openSQLite(at: dbURL)
        sqlite3_close(db)

        XCTAssertThrowsError(try AntigravityTokenLog.read(database: TokenFile(url: dbURL, root: root))) { error in
            guard case .sqlite = error as? AntigravityTokenError else {
                return XCTFail("Expected .sqlite error, got \(error)")
            }
        }
    }

    func testBothFoldersRead() throws {
        let home = try makeTempDir()
        let cliFolder = home.appendingPathComponent("antigravity-cli/conversations")
        let agyFolder = home.appendingPathComponent("antigravity/conversations")
        try FileManager.default.createDirectory(at: cliFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: agyFolder, withIntermediateDirectories: true)

        let db1 = cliFolder.appendingPathComponent("a.db")
        let db2 = agyFolder.appendingPathComponent("b.db")
        try Data().write(to: db1)
        try Data().write(to: db2)

        let files = try AntigravityTokenLog.databases(geminiHome: home)
        XCTAssertEqual(files.map(\.url.path), [db1.path, db2.path].sorted())
    }

    func testNoFoldersThrowsMissing() throws {
        let home = try makeTempDir()
        XCTAssertThrowsError(try AntigravityTokenLog.databases(geminiHome: home)) { error in
            XCTAssertEqual(error as? TokenRootError, .missing)
        }
    }

    func testProtobufWireTypes() throws {
        // #1 varint(150), #2 fixed64, #3 bytes("ab"), #4 fixed32
        var raw = Data()
        raw.append(contentsOf: [0x08, 0x96, 0x01])
        raw.append(contentsOf: [0x11, 1, 2, 3, 4, 5, 6, 7, 8])
        raw.append(contentsOf: [0x1A, 0x02, 0x61, 0x62])
        raw.append(contentsOf: [0x25, 1, 2, 3, 4])

        let fields = try Protobuf.fields(raw)
        XCTAssertEqual(fields.count, 4)
        XCTAssertEqual(fields[0], ProtobufField(number: 1, wireType: 0, varint: 150, bytes: nil))
        XCTAssertEqual(fields[1].number, 2)
        XCTAssertEqual(fields[1].wireType, 1)
        XCTAssertEqual(fields[2], ProtobufField(number: 3, wireType: 2, varint: nil, bytes: Data("ab".utf8)))
        XCTAssertEqual(fields[3].number, 4)
        XCTAssertEqual(fields[3].wireType, 5)

        XCTAssertThrowsError(try Protobuf.fields(Data([0x0B]))) { error in
            XCTAssertEqual(error as? ProtobufError, .malformed(offset: 0))
        }
    }

    func testProtobufMalformedEncodings() throws {
        let cases: [Data] = [
            // 11-byte varint on field 1
            Data([0x08] + Array(repeating: UInt8(0x80), count: 10) + [0x01]),
            // 10-byte varint whose 10th byte is 0x02
            Data([0x08] + Array(repeating: UInt8(0x80), count: 9) + [0x02]),
            // 64-bit field with no bytes
            Data([0x09]),
            // 32-bit field with one byte
            Data([0x0D, 0x00]),
            // field number 0
            Data([0x00, 0x01]),
        ]

        for sample in cases {
            XCTAssertThrowsError(try Protobuf.fields(sample)) { error in
                XCTAssertEqual(error as? ProtobufError, .malformed(offset: 0))
            }
        }
    }
}
