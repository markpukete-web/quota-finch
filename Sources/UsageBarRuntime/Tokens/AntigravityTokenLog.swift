import Darwin
import Foundation
import SQLite3
import UsageBarDomain

enum AntigravityTokenError: Error, Equatable, Sendable {
    case unsafeFile(String)                  // a link, not a regular file, or not owned by this user
    case databaseGone                        // the database itself is missing: it was removed after listing
    case copy(errno: Int32)                  // lstat, opening, copying or the private folder failed
    case changedDuringCopy                   // the source changed during each of 3 copies
    case sqlite(stage: String, code: Int32)
    case row(table: String, index: Int64, reason: String)
}

struct AntigravityGeneration: Equatable, Sendable {
    let database: FileGeneration
    let wal: FileGeneration?
}

struct AntigravityDatabaseRead: Equatable, Sendable {
    let rows: [DatedCounts]
    // One entry per undated row; no cross-row sum runs here so Task 6 can check maxCallsPerRead first (Codex R4).
    let undated: [TokenCounts]
    let generation: AntigravityGeneration
}

enum AntigravityTokenLog {
    private enum WALCopyFailure: Error {
        case gone
    }

    private struct StepIndex {
        var byResponseID: [Data: [Date?]] = [:]
        var timedByGenIndex: [Int64: [Date]] = [:]
    }

    static func databases(geminiHome: URL) throws -> [TokenFile] {
        let roots = [
            geminiHome.appendingPathComponent("antigravity-cli/conversations", isDirectory: true),
            geminiHome.appendingPathComponent("antigravity/conversations", isDirectory: true),
        ]

        var matched: [TokenFile] = []
        var missingCount = 0

        for root in roots {
            do {
                let files = try TokenFolder.regularFiles(in: root, recursive: false)
                for file in files where file.url.lastPathComponent.hasSuffix(".db") {
                    matched.append(file)
                }
            } catch TokenRootError.missing {
                missingCount += 1
            }
        }

        if missingCount == roots.count {
            throw TokenRootError.missing
        }

        return matched.sorted { $0.url.path < $1.url.path }
    }

    static func read(database: TokenFile) throws -> AntigravityDatabaseRead {
        try read(database: database, afterDatabaseCopy: {}, afterCopy: {})
    }

    /// `privateParent` is where the private folder is made. Tests pass a folder of their own, so another process's
    /// private folder in the shared temporary folder cannot fail them (Codex F5, 13 Nov).
    static func read(
        database: TokenFile,
        afterDatabaseCopy: () throws -> Void,
        afterCopy: () throws -> Void,
        privateParent: URL = FileManager.default.temporaryDirectory
    ) throws -> AntigravityDatabaseRead {
        let rootPath = database.root.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        precondition(database.url.path.hasPrefix(prefix), "Database URL must be under walk root")
        let dbRel = String(database.url.path.dropFirst(prefix.count))
        precondition(!dbRel.isEmpty, "Database relative path must not be empty")
        let walRel = dbRel + "-wal"
        let dbName = database.url.lastPathComponent
        let walName = dbName + "-wal"

        // Pin the walk root directory and verify every source with fstatat/openat below it (Codex R3).
        let rootFD = open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else {
            let err = errno
            throw err == ENOENT ? AntigravityTokenError.databaseGone : AntigravityTokenError.copy(errno: err)
        }
        defer { _ = close(rootFD) }

        let currentUID = getuid()

        for _ in 0..<3 {
            let genBefore = try readGeneration(
                rootFD: rootFD,
                dbRel: dbRel,
                walRel: walRel,
                expectedUID: currentUID
            )

            let privateDir = try makePrivateTempDirectory(in: privateParent)
            defer { try? FileManager.default.removeItem(at: privateDir) }

            let dstDB = privateDir.appendingPathComponent(dbName, isDirectory: false)
            try copySourceFile(
                rootFD: rootFD,
                relPath: dbRel,
                to: dstDB,
                isDatabase: true,
                expectedUID: currentUID
            )

            try afterDatabaseCopy()

            // A checkpoint can close and unlink -wal between the database copy and opening -wal;
            // retry as a changed source rather than treating it as a removed database (Codex R1).
            if genBefore.wal != nil {
                let dstWAL = privateDir.appendingPathComponent(walName, isDirectory: false)
                do {
                    try copySourceFile(
                        rootFD: rootFD,
                        relPath: walRel,
                        to: dstWAL,
                        isDatabase: false,
                        expectedUID: currentUID
                    )
                } catch WALCopyFailure.gone {
                    continue
                }
            }

            try afterCopy()

            // Verify source metadata matches after both copies; otherwise a WAL checkpoint during copy
            // can leave an older snapshot with no SQLite error (Codex F1). -shm is rebuilt by SQLite.
            let genAfter = try readGeneration(
                rootFD: rootFD,
                dbRel: dbRel,
                walRel: walRel,
                expectedUID: currentUID
            )
            guard genBefore == genAfter else {
                continue
            }

            return try readCopiedDatabase(at: dstDB, generation: genBefore)
        }

        throw AntigravityTokenError.changedDuringCopy
    }

    private static func readGeneration(
        rootFD: Int32,
        dbRel: String,
        walRel: String,
        expectedUID: uid_t
    ) throws -> AntigravityGeneration {
        guard let dbGen = try lstatSource(rootFD: rootFD, relPath: dbRel, isDatabase: true, expectedUID: expectedUID) else {
            throw AntigravityTokenError.databaseGone
        }
        let walGen = try lstatSource(rootFD: rootFD, relPath: walRel, isDatabase: false, expectedUID: expectedUID)
        return AntigravityGeneration(database: dbGen, wal: walGen)
    }

    private static func lstatSource(
        rootFD: Int32,
        relPath: String,
        isDatabase: Bool,
        expectedUID: uid_t
    ) throws -> FileGeneration? {
        var st = stat()
        if fstatat(rootFD, relPath, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            let err = errno
            if err == ENOENT {
                if isDatabase { throw AntigravityTokenError.databaseGone }
                return nil
            }
            throw AntigravityTokenError.copy(errno: err)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == expectedUID else {
            throw AntigravityTokenError.unsafeFile(relPath)
        }
        return FileGeneration(st)
    }

    private static func makePrivateTempDirectory(in parent: URL) throws -> URL {
        let templatePath = parent
            .appendingPathComponent("quota-finch-tokens-XXXXXX")
            .path
        var buffer = Array(templatePath.utf8CString)
        let ok = buffer.withUnsafeMutableBufferPointer { ptr -> Bool in
            mkdtemp(ptr.baseAddress) != nil
        }
        guard ok else {
            throw AntigravityTokenError.copy(errno: errno)
        }
        return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
    }

    private static func copySourceFile(
        rootFD: Int32,
        relPath: String,
        to dstURL: URL,
        isDatabase: Bool,
        expectedUID: uid_t
    ) throws {
        // O_NOFOLLOW avoids following a link swapped in after lstat (Codex R3);
        // O_NONBLOCK keeps a swapped FIFO from blocking the open before fstat checks it (Codex F8).
        let srcFD = openat(rootFD, relPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard srcFD >= 0 else {
            let err = errno
            if err == ELOOP {
                throw AntigravityTokenError.unsafeFile(relPath)
            }
            if err == ENOENT {
                throw isDatabase ? AntigravityTokenError.databaseGone : WALCopyFailure.gone
            }
            throw AntigravityTokenError.copy(errno: err)
        }
        defer { _ = close(srcFD) }

        var st = stat()
        guard fstat(srcFD, &st) == 0 else {
            throw AntigravityTokenError.copy(errno: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == expectedUID else {
            throw AntigravityTokenError.unsafeFile(relPath)
        }

        let dstFD = open(dstURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard dstFD >= 0 else {
            throw AntigravityTokenError.copy(errno: errno)
        }
        defer { _ = close(dstFD) }

        guard fcopyfile(srcFD, dstFD, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
            throw AntigravityTokenError.copy(errno: errno)
        }
    }

    private static func readCopiedDatabase(at dbURL: URL, generation: AntigravityGeneration) throws -> AntigravityDatabaseRead {
        var db: OpaquePointer?
        // Read-write, on the private copy only: agy leaves its databases in WAL mode with no -wal, and the system
        // SQLite will not open such a file read-only (error 14 on all 216 of Mark's, 13 Nov). The sources are only
        // ever opened to copy them.
        let openRC = sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil)
        defer {
            if let db { _ = sqlite3_close(db) }
        }
        guard openRC == SQLITE_OK, let handle = db else {
            throw AntigravityTokenError.sqlite(stage: "open", code: openRC)
        }

        let stepIndex = try readSteps(from: handle)
        let (rows, undated) = try readGenMetadata(from: handle, steps: stepIndex)
        return AntigravityDatabaseRead(rows: rows, undated: undated, generation: generation)
    }

    private static func readSteps(from db: OpaquePointer) throws -> StepIndex {
        let sql = "SELECT idx, metadata FROM steps"
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            throw AntigravityTokenError.sqlite(stage: "prepare_steps", code: prepRC)
        }
        defer { sqlite3_finalize(stmt) }

        var index = StepIndex()
        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_DONE { break }
            guard stepRC == SQLITE_ROW else {
                throw AntigravityTokenError.sqlite(stage: "step_steps", code: stepRC)
            }

            let rowIdx = try requireIntegerColumn(stmt, col: 0, table: "steps", rowIndex: 0)
            let blob = try requireBlobColumn(stmt, col: 1, table: "steps", rowIndex: rowIdx)
            let topFields = try decodeProtobuf(blob, table: "steps", rowIndex: rowIdx)

            let field1Data = try optionalUniqueBytes(topFields, number: 1, table: "steps", rowIndex: rowIdx)
            let stepDate = try parseTimestamp(field1Data, table: "steps", rowIndex: rowIdx)

            if let field9Data = try optionalUniqueBytes(topFields, number: 9, table: "steps", rowIndex: rowIdx) {
                let f9Fields = try decodeProtobuf(field9Data, table: "steps", rowIndex: rowIdx)
                if let respID = try optionalUniqueBytes(f9Fields, number: 11, table: "steps", rowIndex: rowIdx),
                   !respID.isEmpty {
                    index.byResponseID[respID, default: []].append(stepDate)
                }
            }

            if let stepDate,
               let field20Data = try optionalUniqueBytes(topFields, number: 20, table: "steps", rowIndex: rowIdx) {
                let f20Fields = try decodeProtobuf(field20Data, table: "steps", rowIndex: rowIdx)
                if let genIdx64 = try optionalUniqueVarint(f20Fields, number: 3, table: "steps", rowIndex: rowIdx) {
                    guard let genIdx = Int64(exactly: genIdx64) else {
                        throw AntigravityTokenError.row(table: "steps", index: rowIdx, reason: "gen index out of Int64 range")
                    }
                    index.timedByGenIndex[genIdx, default: []].append(stepDate)
                }
            }
        }

        return index
    }

    private static func readGenMetadata(
        from db: OpaquePointer,
        steps: StepIndex
    ) throws -> (rows: [DatedCounts], undated: [TokenCounts]) {
        let sql = "SELECT idx, data FROM gen_metadata"
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            throw AntigravityTokenError.sqlite(stage: "prepare_gen_metadata", code: prepRC)
        }
        defer { sqlite3_finalize(stmt) }

        var rows: [DatedCounts] = []
        var undated: [TokenCounts] = []

        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_DONE { break }
            guard stepRC == SQLITE_ROW else {
                throw AntigravityTokenError.sqlite(stage: "step_gen_metadata", code: stepRC)
            }

            let rowIdx = try requireIntegerColumn(stmt, col: 0, table: "gen_metadata", rowIndex: 0)
            let blob = try requireBlobColumn(stmt, col: 1, table: "gen_metadata", rowIndex: rowIdx)
            let topFields = try decodeProtobuf(blob, table: "gen_metadata", rowIndex: rowIdx)

            guard let chatModelData = try optionalUniqueBytes(topFields, number: 1, table: "gen_metadata", rowIndex: rowIdx) else {
                throw AntigravityTokenError.row(table: "gen_metadata", index: rowIdx, reason: "missing chat model field 1")
            }
            let chatModelFields = try decodeProtobuf(chatModelData, table: "gen_metadata", rowIndex: rowIdx)

            guard let usageData = try optionalUniqueBytes(chatModelFields, number: 4, table: "gen_metadata", rowIndex: rowIdx) else {
                throw AntigravityTokenError.row(table: "gen_metadata", index: rowIdx, reason: "missing usage field 4")
            }
            let usageFields = try decodeProtobuf(usageData, table: "gen_metadata", rowIndex: rowIdx)

            let input = try optionalCountVarint(usageFields, number: 2, rowIndex: rowIdx)
            let output = try optionalCountVarint(usageFields, number: 3, rowIndex: rowIdx)
            let cacheWrite = try optionalCountVarint(usageFields, number: 4, rowIndex: rowIdx)
            // Cache read (#5) sits outside input (#2) (#5 > #2 on 52,983 rows, shape-v3facts2.txt).
            let cacheRead = try optionalCountVarint(usageFields, number: 5, rowIndex: rowIdx)
            let responseID = try optionalUniqueBytes(usageFields, number: 11, table: "gen_metadata", rowIndex: rowIdx)

            let counts = TokenCounts(
                input: input,
                cacheWrite: cacheWrite,
                cacheRead: cacheRead,
                output: output,
                unsplit: 0
            )

            // Date rules in priority order; agy 1.1.18's #9.#10 is undecoded (antigravity_cli.rs:614).
            // Gen index (#20.#3) is ambiguous on 50,119 rows, so response id (#11) takes priority.
            var resolvedDate: Date?
            if let field9Data = try optionalUniqueBytes(chatModelFields, number: 9, table: "gen_metadata", rowIndex: rowIdx) {
                let f9Fields = try decodeProtobuf(field9Data, table: "gen_metadata", rowIndex: rowIdx)
                let f4Data = try optionalUniqueBytes(f9Fields, number: 4, table: "gen_metadata", rowIndex: rowIdx)
                resolvedDate = try parseTimestamp(f4Data, table: "gen_metadata", rowIndex: rowIdx)
            }

            if resolvedDate == nil, let responseID, !responseID.isEmpty,
               let stepMatches = steps.byResponseID[responseID],
               stepMatches.count == 1,
               let stepDate = stepMatches[0] {
                resolvedDate = stepDate
            }

            if resolvedDate == nil,
               let timedMatches = steps.timedByGenIndex[rowIdx],
               timedMatches.count == 1 {
                resolvedDate = timedMatches[0]
            }

            if let resolvedDate {
                rows.append(DatedCounts(at: resolvedDate, counts: counts))
            } else {
                undated.append(counts)
            }
        }

        return (rows, undated)
    }

    private static func requireIntegerColumn(
        _ stmt: OpaquePointer,
        col: Int32,
        table: String,
        rowIndex: Int64
    ) throws -> Int64 {
        guard sqlite3_column_type(stmt, col) == SQLITE_INTEGER else {
            throw AntigravityTokenError.row(table: table, index: rowIndex, reason: "column \(col) is not INTEGER")
        }
        return sqlite3_column_int64(stmt, col)
    }

    private static func requireBlobColumn(
        _ stmt: OpaquePointer,
        col: Int32,
        table: String,
        rowIndex: Int64
    ) throws -> Data {
        guard sqlite3_column_type(stmt, col) == SQLITE_BLOB else {
            throw AntigravityTokenError.row(table: table, index: rowIndex, reason: "column \(col) is not BLOB")
        }
        let byteCount = Int(sqlite3_column_bytes(stmt, col))
        guard byteCount > 0, let ptr = sqlite3_column_blob(stmt, col) else {
            return Data()
        }
        return Data(bytes: ptr, count: byteCount)
    }

    private static func decodeProtobuf(_ data: Data, table: String, rowIndex: Int64) throws -> [ProtobufField] {
        do {
            return try Protobuf.fields(data)
        } catch {
            throw AntigravityTokenError.row(table: table, index: rowIndex, reason: String(describing: error))
        }
    }

    private static func optionalUniqueBytes(
        _ fields: [ProtobufField],
        number: Int,
        table: String,
        rowIndex: Int64
    ) throws -> Data? {
        var found: Data?
        for field in fields where field.number == number {
            guard field.wireType == 2, let bytes = field.bytes else {
                throw AntigravityTokenError.row(table: table, index: rowIndex, reason: "field \(number) has wrong wire type")
            }
            guard found == nil else {
                throw AntigravityTokenError.row(table: table, index: rowIndex, reason: "field \(number) repeated")
            }
            found = bytes
        }
        return found
    }

    private static func optionalUniqueVarint(
        _ fields: [ProtobufField],
        number: Int,
        table: String,
        rowIndex: Int64
    ) throws -> UInt64? {
        var found: UInt64?
        for field in fields where field.number == number {
            guard field.wireType == 0, let value = field.varint else {
                throw AntigravityTokenError.row(table: table, index: rowIndex, reason: "field \(number) has wrong wire type")
            }
            guard found == nil else {
                throw AntigravityTokenError.row(table: table, index: rowIndex, reason: "field \(number) repeated")
            }
            found = value
        }
        return found
    }

    private static func optionalCountVarint(
        _ fields: [ProtobufField],
        number: Int,
        rowIndex: Int64
    ) throws -> Int {
        guard let raw = try optionalUniqueVarint(fields, number: number, table: "gen_metadata", rowIndex: rowIndex) else {
            return 0
        }
        guard raw <= UInt64(TokenCounts.maxPerCall) else {
            throw AntigravityTokenError.row(table: "gen_metadata", index: rowIndex, reason: "field \(number) exceeds maxPerCall")
        }
        return Int(raw)
    }

    private static func parseTimestamp(
        _ data: Data?,
        table: String,
        rowIndex: Int64
    ) throws -> Date? {
        guard let data else { return nil }
        let fields = try decodeProtobuf(data, table: table, rowIndex: rowIndex)
        guard let rawSeconds = try optionalUniqueVarint(fields, number: 1, table: table, rowIndex: rowIndex) else {
            return nil
        }
        guard let seconds = Int64(exactly: rawSeconds) else {
            throw AntigravityTokenError.row(table: table, index: rowIndex, reason: "timestamp seconds out of Int64 range")
        }
        guard seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }
}
