import Darwin
import Foundation
import SQLite3
import XCTest
import os
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

/// Records hook calls from the ledger's actor; the hooks are `@Sendable`.
final class TokenHookLog: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [String]())
    func add(_ url: URL) { state.withLock { $0.append(url.path) } }
    func count(_ suffix: String) -> Int { state.withLock { $0.filter { $0.hasSuffix(suffix) }.count } }
}

final class TokenLedgerDiagnostics: RuntimeDiagnostics, Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [String]())
    var messages: [String] { state.withLock { $0 } }
    func record(_ event: CoordinatorDiagnosticEvent) {}
    func logInfo(_ message: String) { state.withLock { $0.append(message) } }
}

final class TokenLedgerTests: XCTestCase {
    // MARK: helpers

    private func makeHome() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokenLedgerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.resolvingSymlinksInPath()
    }

    private func calendar(_ zone: String = "Australia/Brisbane") -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: zone)!
        return cal
    }

    @discardableResult
    private func write(_ home: URL, _ relative: String, _ lines: [String]) throws -> URL {
        let url = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: url)
        return url
    }

    private func claudeLine(_ id: String, output: Int, at timestamp: String = "2026-11-01T01:00:00.000Z") -> String {
        "{\"requestId\":\"req_\(id)\",\"timestamp\":\"\(timestamp)\",\"message\":{\"id\":\"\(id)\",\"usage\":{\"input_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":\(output)}}}"
    }

    private func block(_ n: Int) -> String {
        "{\"input_tokens\":\(n),\"cached_input_tokens\":0,\"output_tokens\":0,\"total_tokens\":\(n)}"
    }

    private func codexRecord(_ responseID: String, output: Int, at timestamp: String = "2026-11-01T00:00:00.000Z") -> String {
        "{\"timestamp\":\"\(timestamp)\",\"type\":\"token_usage_record\",\"payload\":{\"response_id\":\"\(responseID)\",\"usage\":{\"input_tokens\":0,\"cached_input_tokens\":0,\"output_tokens\":\(output),\"total_tokens\":\(output)}}}"
    }

    /// A session worth 150: a 100-token rise, then a 50-token receipt (reference-selftest.py).
    private var session150: [String] {
        [
            "{\"timestamp\":\"2026-11-01T00:00:00.000Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":\(block(100)),\"last_token_usage\":\(block(100))}}}",
            "{\"timestamp\":\"2026-11-01T00:00:00.000Z\",\"type\":\"token_usage_record\",\"payload\":{\"response_id\":\"r1\",\"usage\":\(block(50))}}",
        ]
    }

    /// The three lines inside `codex-session.jsonl.zst` (plan Task 4), worth 35.
    private var fixtureLines: [String] {
        [
            "{\"timestamp\":\"2026-11-01T00:00:00.000Z\",\"type\":\"session_meta\",\"payload\":{}}",
            "{\"timestamp\":\"2026-11-01T00:00:00.000Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":10,\"cached_input_tokens\":4,\"output_tokens\":2,\"total_tokens\":12},\"last_token_usage\":{\"input_tokens\":10,\"cached_input_tokens\":4,\"output_tokens\":2,\"total_tokens\":12}}}}",
            "{\"timestamp\":\"2026-11-01T00:00:00.000Z\",\"type\":\"token_usage_record\",\"payload\":{\"response_id\":\"resp_fixture\",\"usage\":{\"input_tokens\":20,\"cached_input_tokens\":8,\"output_tokens\":3,\"total_tokens\":23}}}",
        ]
    }

    private var fixtureZst: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/tokens/codex-session.jsonl.zst")
    }

    private func ledger(
        _ home: URL,
        diagnostics: (any RuntimeDiagnostics)? = nil,
        onFileRead: (@Sendable (URL) -> Void)? = nil,
        onRootListed: (@Sendable (URL) -> Void)? = nil,
        maxCalls: Int = TokenCounts.maxCallsPerRead,
        fileWidth: Int = 4   // the production width, so every ledger test also runs the threaded read
    ) -> TokenLedger {
        TokenLedger(home: home, diagnostics: diagnostics, onFileRead: onFileRead, onRootListed: onRootListed,
                    maxCalls: maxCalls, fileWidth: fileWidth)
    }

    private func log(_ result: [ProviderID: TokenLogRead], _ provider: ProviderID,
                     file: StaticString = #filePath, line: UInt = #line) -> TokenLog? {
        guard case .read(let log)? = result[provider] else {
            XCTFail("\(provider.rawValue) is \(String(describing: result[provider])), not a read", file: file, line: line)
            return nil
        }
        return log
    }

    private func total(_ result: [ProviderID: TokenLogRead], _ provider: ProviderID,
                       file: StaticString = #filePath, line: UInt = #line) -> Int? {
        log(result, provider, file: file, line: line)?.days.values.reduce(0) { $0 + $1.total }
    }

    private func move(_ from: URL, _ to: URL) {
        try? FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertEqual(rename(from.path, to.path), 0, "rename \(from.lastPathComponent)")
    }

    // Antigravity: one `gen_metadata` row whose chat model carries its own time.
    private func varint(_ value: UInt64) -> Data {
        var v = value, out = Data()
        repeat {
            var byte = UInt8(v & 0x7F); v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }
    private func bytesField(_ number: Int, _ payload: Data) -> Data {
        varint(UInt64(number << 3 | 2)) + varint(UInt64(payload.count)) + payload
    }

    @discardableResult
    private func writeDatabase(_ home: URL, input: UInt64, seconds: UInt64 = 1_762_000_000) throws -> URL {
        let url = home.appendingPathComponent(".gemini/antigravity-cli/conversations/conv.db")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS steps(idx INTEGER, metadata BLOB); CREATE TABLE IF NOT EXISTS gen_metadata(idx INTEGER, data BLOB); DELETE FROM gen_metadata;", nil, nil, nil), SQLITE_OK)
        let usage = varint(2 << 3) + varint(input)
        let timestamp = bytesField(4, varint(1 << 3) + varint(seconds))
        let row = bytesField(1, bytesField(4, usage) + bytesField(9, timestamp))
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO gen_metadata(idx, data) VALUES (1, ?)", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        row.withUnsafeBytes { _ = sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32(row.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        return url
    }

    // MARK: cache

    func testUnchangedFileNotReadAgain() async throws {
        let home = try makeHome()
        try write(home, ".claude/projects/p/a.jsonl", [claudeLine("m1", output: 5)])
        let hooks = TokenHookLog()
        let ledger = ledger(home, onFileRead: { hooks.add($0) })

        let first = await ledger.read(calendar: calendar())
        let second = await ledger.read(calendar: calendar())

        XCTAssertEqual(total(first, .claude), 5)
        XCTAssertEqual(total(second, .claude), 5)
        XCTAssertEqual(hooks.count("a.jsonl"), 1)
    }

    func testGrownFileReadAgain() async throws {
        let home = try makeHome()
        let file = try write(home, ".claude/projects/p/a.jsonl", [claudeLine("m1", output: 5)])
        let hooks = TokenHookLog()
        let ledger = ledger(home, onFileRead: { hooks.add($0) })
        _ = await ledger.read(calendar: calendar())

        try write(home, ".claude/projects/p/a.jsonl", [claudeLine("m1", output: 5), claudeLine("m2", output: 7)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let second = await ledger.read(calendar: calendar())

        XCTAssertEqual(total(second, .claude), 12)
        XCTAssertEqual(hooks.count("a.jsonl"), 2)
    }

    func testRewrittenDatabaseReadAgain() async throws {
        let home = try makeHome()
        let db = try writeDatabase(home, input: 3)
        let hooks = TokenHookLog()
        let ledger = ledger(home, onFileRead: { hooks.add($0) })
        let first = await ledger.read(calendar: calendar())
        let size = try FileManager.default.attributesOfItem(atPath: db.path)[.size] as? Int

        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: db.path)
        let second = await ledger.read(calendar: calendar())

        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: db.path)[.size] as? Int, size)
        XCTAssertEqual(total(first, .antigravity), 3)
        XCTAssertEqual(total(second, .antigravity), 3)
        XCTAssertEqual(hooks.count("conv.db"), 2)
    }

    func testRemovedFileDropsOut() async throws {
        let home = try makeHome()
        try write(home, ".claude/projects/p/a.jsonl", [claudeLine("m1", output: 5)])
        let b = try write(home, ".claude/projects/p/b.jsonl", [claudeLine("m2", output: 7)])
        let ledger = ledger(home)
        let first = await ledger.read(calendar: calendar())

        try FileManager.default.removeItem(at: b)
        let second = await ledger.read(calendar: calendar())

        XCTAssertEqual(total(first, .claude), 12)
        XCTAssertEqual(total(second, .claude), 5)
        XCTAssertEqual(log(second, .claude)?.failures, [])
    }

    func testTimeZoneChangeRecomputesDays() async throws {
        let home = try makeHome()
        try write(home, ".codex/sessions/2026/11/12/rollout-tz.jsonl",
                  [codexRecord("r_tz", output: 9, at: "2026-11-12T15:30:00.000Z")])
        let hooks = TokenHookLog()
        let ledger = ledger(home, onFileRead: { hooks.add($0) })
        let brisbane = calendar(), london = calendar("Europe/London")

        let inBrisbane = await ledger.read(calendar: brisbane)
        let inLondon = await ledger.read(calendar: london)

        let nov13 = brisbane.date(from: DateComponents(year: 2026, month: 11, day: 13))!
        let nov12 = london.date(from: DateComponents(year: 2026, month: 11, day: 12))!
        XCTAssertEqual(log(inBrisbane, .codex)?.days, [nov13: TokenCounts(output: 9)])
        XCTAssertEqual(log(inLondon, .codex)?.days, [nov12: TokenCounts(output: 9)])
        XCTAssertEqual(hooks.count("rollout-tz.jsonl"), 1)
    }

    func testFailureNotCached() async throws {
        let home = try makeHome()
        try write(home, ".claude/projects/p/bad.jsonl", ["{\"usage\":"])
        let hooks = TokenHookLog()
        let diagnostics = TokenLedgerDiagnostics()
        let ledger = ledger(home, diagnostics: diagnostics, onFileRead: { hooks.add($0) })

        let first = await ledger.read(calendar: calendar())
        let second = await ledger.read(calendar: calendar())

        XCTAssertEqual(hooks.count("bad.jsonl"), 2)
        for result in [first, second] {
            XCTAssertEqual(log(result, .claude)?.failures.map(\.file), ["bad.jsonl"])
            XCTAssertEqual(log(result, .claude)?.failures.map(\.kind), [.unexpectedFormat])
        }
        // Logged once: the file did not change between the two reads.
        XCTAssertEqual(diagnostics.messages.filter { $0.contains("bad.jsonl") }.count, 1)
    }

    // MARK: folders and gone files

    func testMissingFoldersAreNoLogs() async throws {
        let home = try makeHome()
        let result = await ledger(home).read(calendar: calendar())
        XCTAssertEqual(result, [.claude: .noLogs, .codex: .noLogs, .antigravity: .noLogs])
    }

    func testUnreadableFolderCarriesErrno() async throws {
        let home = try makeHome()
        let projects = home.appendingPathComponent(".claude/projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(projects.path, 0o000), 0)
        defer { _ = chmod(projects.path, 0o700) }

        let result = await ledger(home).read(calendar: calendar())

        XCTAssertEqual(result[.claude], .unreadable(errno: EACCES))
    }

    func testFileGoneWhenOpenedDropsOut() async throws {
        let home = try makeHome()
        try write(home, ".claude/projects/p/a.jsonl", [claudeLine("m1", output: 5)])
        let gone = try write(home, ".claude/projects/p/gone.jsonl", [claudeLine("m2", output: 7)])
        let ledger = ledger(home, onFileRead: { url in
            if url.lastPathComponent == "gone.jsonl" { try? FileManager.default.removeItem(at: gone) }
        })

        let result = await ledger.read(calendar: calendar())

        XCTAssertEqual(total(result, .claude), 5)
        XCTAssertEqual(log(result, .claude)?.failures, [])
    }

    // MARK: threads (16 Nov): the files not cached are read on `fileWidth` threads, and applied in file order

    func testChangedFilesAreReadAtOnce() async throws {
        let home = try makeHome()
        for name in ["a", "b", "c", "d"] {
            try write(home, ".claude/projects/p/\(name).jsonl", [claudeLine("m_\(name)", output: 1)])
        }
        // Each read waits in the hook for a second read to arrive. One file at a time never sees two, and gives up once.
        let inside = OSAllocatedUnfairLock(initialState: (now: 0, most: 0, gaveUp: false))
        let ledger = ledger(home, onFileRead: { _ in
            inside.withLock { $0.now += 1; $0.most = max($0.most, $0.now) }
            let deadline = Date().addingTimeInterval(5)
            while inside.withLock({ $0.most < 2 && !$0.gaveUp }) {
                if Date() > deadline { inside.withLock { $0.gaveUp = true } }
                usleep(1_000)
            }
            inside.withLock { $0.now -= 1 }
        }, fileWidth: 4)

        let result = await ledger.read(calendar: calendar())

        XCTAssertEqual(total(result, .claude), 4)
        XCTAssertGreaterThanOrEqual(inside.withLock { $0.most }, 2, "no two files were read at once")
    }

    func testThreadedReadMatchesOneAtATime() async throws {
        let home = try makeHome()
        // Same reply, same time, two counts: the later file in path order wins, so the total says which order was used.
        try write(home, ".claude/projects/p/a.jsonl", [claudeLine("m_same", output: 10), claudeLine("m_a", output: 1)])
        try write(home, ".claude/projects/p/b.jsonl", [claudeLine("m_same", output: 25)])
        try write(home, ".claude/projects/p/c.jsonl", [claudeLine("m_c", output: 100)])
        try write(home, ".codex/sessions/2026/11/01/rollout-a.jsonl", [codexRecord("r_same", output: 1), codexRecord("r_a", output: 5)])
        try write(home, ".codex/sessions/2026/11/01/rollout-b.jsonl", [codexRecord("r_same", output: 2)])
        try write(home, ".codex/sessions/2026/11/01/rollout-c.jsonl", [codexRecord("r_c", output: 11)])
        // a waits longest and c not at all, so on threads the files finish in reverse path order.
        let delay: @Sendable (URL) -> Void = { url in
            switch url.deletingPathExtension().lastPathComponent.last {
            case "a": usleep(300_000)
            case "b": usleep(150_000)
            default: break
            }
        }

        let threaded = await ledger(home, onFileRead: delay, fileWidth: 4).read(calendar: calendar())
        let single = await ledger(home, onFileRead: delay, fileWidth: 1).read(calendar: calendar())

        XCTAssertEqual(total(threaded, .claude), 126)   // b's copy of m_same (25), m_a (1), m_c (100)
        XCTAssertEqual(threaded[.claude], single[.claude])
        XCTAssertEqual(log(threaded, .codex)?.failures.map(\.file), ["rollout-a.jsonl", "rollout-b.jsonl"])
        XCTAssertEqual(total(threaded, .codex), 11)
        XCTAssertEqual(threaded[.codex], single[.codex])
    }

    /// The key is taken before the read, so a file that changes while it is read is read again next time. With the key
    /// taken after, the second read would use the cache and miss a line added after the reader passed the old end.
    func testLineAppendedDuringReadIsCountedNextTime() async throws {
        let home = try makeHome()
        try write(home, ".claude/projects/p/a.jsonl", [claudeLine("m1", output: 5)])
        let appended = OSAllocatedUnfairLock(initialState: false)
        let hooks = TokenHookLog()
        let line = Data((claudeLine("m2", output: 7) + "\n").utf8)
        let ledger = ledger(home, onFileRead: { url in
            hooks.add(url)
            guard appended.withLock({ let was = $0; $0 = true; return !was }),
                  let handle = try? FileHandle(forWritingTo: url) else { return }
            handle.seekToEndOfFile()
            handle.write(line)
            try? handle.close()
        })

        _ = await ledger.read(calendar: calendar())
        let second = await ledger.read(calendar: calendar())

        XCTAssertEqual(total(second, .claude), 12)
        XCTAssertEqual(hooks.count("a.jsonl"), 2, "the changed file was not read again")
    }

    func testFileWidthFollowsTheAllocatorSetting() {
        XCTAssertEqual(TokenLedger.fileWidth(environment: ["MallocLargeCache": "0"]), 4)
        XCTAssertEqual(TokenLedger.fileWidth(environment: [:]), 1)
        XCTAssertEqual(TokenLedger.fileWidth(environment: ["MallocLargeCache": "1"]), 1)
    }

    // MARK: Codex moves (Codex C1): each session counted once, with no failure

    func testCodexCompressedDuringReadIsCountedOnce() async throws {
        let home = try makeHome()
        let plain = try write(home, ".codex/sessions/2026/11/01/rollout-x.jsonl", fixtureLines)
        let zst = plain.appendingPathExtension("zst")
        let done = OSAllocatedUnfairLock(initialState: false)
        let ledger = ledger(home, onFileRead: { url in
            guard url.path == plain.path, done.withLock({ let was = $0; $0 = true; return !was }) else { return }
            try? FileManager.default.copyItem(at: self.fixtureZst, to: zst)
            try? FileManager.default.removeItem(at: plain)
        })

        let result = await ledger.read(calendar: calendar())

        XCTAssertEqual(total(result, .codex), 35)
        XCTAssertEqual(log(result, .codex)?.failures, [])
    }

    func testCodexDecompressedDuringReadIsCountedOnce() async throws {
        let home = try makeHome()
        let folder = home.appendingPathComponent(".codex/sessions/2026/11/01")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let zst = folder.appendingPathComponent("rollout-x.jsonl.zst")
        try FileManager.default.copyItem(at: fixtureZst, to: zst)
        let lines = fixtureLines
        let done = OSAllocatedUnfairLock(initialState: false)
        let ledger = ledger(home, onFileRead: { url in
            guard url.path == zst.path, done.withLock({ let was = $0; $0 = true; return !was }) else { return }
            try? Data(lines.map { $0 + "\n" }.joined().utf8).write(to: folder.appendingPathComponent("rollout-x.jsonl"))
            try? FileManager.default.removeItem(at: zst)
        })

        let result = await ledger.read(calendar: calendar())

        XCTAssertEqual(total(result, .codex), 35)
        XCTAssertEqual(log(result, .codex)?.failures, [])
    }

    func testUnarchivedBetweenWalksIsCounted() async throws {
        let home = try makeHome()
        let archived = try write(home, ".codex/archived_sessions/rollout-one.jsonl", session150)
        let live = home.appendingPathComponent(".codex/sessions/2026/11/01/rollout-one.jsonl")
        try FileManager.default.createDirectory(at: live.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sessionsWalks = OSAllocatedUnfairLock(initialState: 0)
        let ledger = ledger(home, onRootListed: { root in
            guard root.lastPathComponent == "sessions" else { return }
            if sessionsWalks.withLock({ $0 += 1; return $0 }) == 1 { self.move(archived, live) }
        })

        let result = await ledger.read(calendar: calendar())

        XCTAssertEqual(total(result, .codex), 150)
        XCTAssertEqual(log(result, .codex)?.failures, [])
    }

    func testMovedDuringSecondListingIsCounted() async throws {
        let home = try makeHome()
        let archived = try write(home, ".codex/archived_sessions/rollout-one.jsonl", session150)
        let live = home.appendingPathComponent(".codex/sessions/2026/11/01/rollout-one.jsonl")
        try FileManager.default.createDirectory(at: live.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sessionsWalks = OSAllocatedUnfairLock(initialState: 0)
        let ledger = ledger(home, onRootListed: { root in
            guard root.lastPathComponent == "sessions" else { return }
            if sessionsWalks.withLock({ $0 += 1; return $0 }) == 2 { self.move(archived, live) }
        })

        let result = await ledger.read(calendar: calendar())

        XCTAssertEqual(total(result, .codex), 150)
        XCTAssertEqual(log(result, .codex)?.failures, [])
    }

    func testArchivedAndRestoredDuringReadCountsRisesOnce() async throws {
        let home = try makeHome()
        let live = try write(home, ".codex/sessions/2026/11/01/rollout-one.jsonl", session150)
        let archived = home.appendingPathComponent(".codex/archived_sessions/rollout-one.jsonl")
        try FileManager.default.createDirectory(at: archived.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sessionsWalks = OSAllocatedUnfairLock(initialState: 0)
        let ledger = ledger(home, onFileRead: { url in
            if url.path == live.path, FileManager.default.fileExists(atPath: archived.path) { self.move(archived, live) }
        }, onRootListed: { root in
            guard root.lastPathComponent == "sessions" else { return }
            if sessionsWalks.withLock({ $0 += 1; return $0 }) == 1 { self.move(live, archived) }
        })

        let result = await ledger.read(calendar: calendar())

        XCTAssertEqual(total(result, .codex), 150)
        XCTAssertEqual(log(result, .codex)?.failures, [])
    }

    /// Codex's own control for C1 (CODEX-C1-AMENDMENT-CHECK.md): the session is archived after the `sessions` walk of
    /// both listings and restored before its live path is read. Both listings name the same two files, so only the
    /// folders' generations show the change. Comparing names alone counts the rise twice: 250.
    func testBalancedMovesInBothListingsAreCaught() async throws {
        let home = try makeHome()
        let live = try write(home, ".codex/sessions/2026/11/01/rollout-one.jsonl", session150)
        let archived = home.appendingPathComponent(".codex/archived_sessions/rollout-one.jsonl")
        try FileManager.default.createDirectory(at: archived.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sessionsWalks = OSAllocatedUnfairLock(initialState: 0)
        let ledger = ledger(home, onFileRead: { url in
            if url.path == live.path, FileManager.default.fileExists(atPath: archived.path) { self.move(archived, live) }
        }, onRootListed: { root in
            guard root.lastPathComponent == "sessions" else { return }
            if sessionsWalks.withLock({ $0 += 1; return $0 }) <= 2 { self.move(live, archived) }
        })

        let result = await ledger.read(calendar: calendar())

        XCTAssertEqual(total(result, .codex), 150)
        XCTAssertEqual(log(result, .codex)?.failures, [])
    }

    func testCodexChangingEveryAttemptIsChangedWhileReading() async throws {
        let home = try makeHome()
        try write(home, ".codex/sessions/2026/11/01/rollout-one.jsonl", session150)
        let folder = home.appendingPathComponent(".codex/sessions/2026/11/01")
        let added = OSAllocatedUnfairLock(initialState: 0)
        let ledger = ledger(home, onRootListed: { root in
            guard root.lastPathComponent == "sessions" else { return }
            let n = added.withLock { $0 += 1; return $0 }
            FileManager.default.createFile(atPath: folder.appendingPathComponent("rollout-new-\(n).jsonl").path, contents: Data())
        })

        let result = await ledger.read(calendar: calendar())

        XCTAssertEqual(result[.codex], .changedWhileReading)
        XCTAssertEqual(added.withLock { $0 }, 6)   // two listings in each of 3 attempts
    }

    func testCodexConflictReportsBothFiles() async throws {
        let home = try makeHome()
        try write(home, ".codex/sessions/2026/11/01/rollout-a.jsonl", [codexRecord("r_same", output: 1), codexRecord("r_a", output: 5)])
        try write(home, ".codex/sessions/2026/11/01/rollout-b.jsonl", [codexRecord("r_same", output: 2), codexRecord("r_b", output: 7)])
        try write(home, ".codex/sessions/2026/11/01/rollout-c.jsonl", [codexRecord("r_c", output: 11)])

        let result = await ledger(home).read(calendar: calendar())

        let failures = log(result, .codex)?.failures ?? []
        XCTAssertEqual(failures.map(\.file), ["rollout-a.jsonl", "rollout-b.jsonl"])
        XCTAssertEqual(Set(failures.map(\.kind)), [.unexpectedFormat])
        XCTAssertEqual(Set(failures.map(\.reason)), ["conflicting copies of a receipt"])
        XCTAssertEqual(total(result, .codex), 11)
    }

    // MARK: Antigravity

    func testDatabaseGoneDropsOut() async throws {
        let home = try makeHome()
        let db = try writeDatabase(home, input: 3)
        let ledger = ledger(home, onFileRead: { url in
            if url.path == db.path { try? FileManager.default.removeItem(at: db) }
        })

        let result = await ledger.read(calendar: calendar())

        XCTAssertEqual(total(result, .antigravity), 0)
        XCTAssertEqual(log(result, .antigravity)?.failures, [])
    }

    func testWALGoneIsNotDatabaseGone() {
        // A copy that fails with ENOENT is a failed read, not a removed database (Codex R1).
        XCTAssertEqual(TokenLedger.classify(AntigravityTokenError.copy(errno: ENOENT)), .failure(.unreadable))
        XCTAssertEqual(TokenLedger.classify(AntigravityTokenError.databaseGone), .gone)
    }

    // MARK: call budget and error kinds

    func testCallBudget() async throws {
        let home = try makeHome()
        try write(home, ".claude/projects/p/a.jsonl", [claudeLine("m1", output: 1), claudeLine("m2", output: 2)])
        let two = await ledger(home, maxCalls: 2).read(calendar: calendar())
        XCTAssertEqual(total(two, .claude), 3)

        try write(home, ".claude/projects/p/b.jsonl", [claudeLine("m3", output: 4)])
        let three = await ledger(home, maxCalls: 2).read(calendar: calendar())
        XCTAssertEqual(three[.claude], .tooManyCalls(count: 3))

        // Codex and Antigravity check the budget in their own code (gate rows T6-budget-codex, T6-budget-antigravity).
        let other = try makeHome()
        try write(other, ".codex/sessions/2026/11/01/rollout-a.jsonl", [codexRecord("r1", output: 1), codexRecord("r2", output: 2)])
        try writeDatabase(other, input: 5)
        let one = await ledger(other, maxCalls: 1).read(calendar: calendar())
        XCTAssertEqual(one[.codex], .tooManyCalls(count: 2))
        XCTAssertEqual(total(one, .antigravity), 5)
        let none = await ledger(other, maxCalls: 0).read(calendar: calendar())
        XCTAssertEqual(none[.antigravity], .tooManyCalls(count: 1))
    }

    /// An -wal that cannot be stat'd is not taken for no -wal. If it were, a cached count would stand for a database
    /// whose -wal had changed (Codex F2, 13 Nov). A 253-character name makes its "-wal" too long for lstat.
    func testUnknownWALIsNotNoWAL() throws {
        let folder = try makeHome()
        let long = folder.appendingPathComponent(String(repeating: "x", count: 250) + ".db")
        try Data().write(to: long)
        XCTAssertNil(TokenLedger.antigravityGeneration(of: long.path))

        let short = folder.appendingPathComponent("conv.db")
        try Data().write(to: short)
        let known = TokenLedger.antigravityGeneration(of: short.path)
        XCTAssertNotNil(known)
        XCTAssertNil(known?.wal)   // no -wal, and lstat said so
    }

    /// A failure is logged again when only the -wal changes: agy writes to its -wal and leaves the database file alone
    /// until a checkpoint (Codex F3, 13 Nov). An unchanged repeat is still logged once.
    func testAntigravityFailureLoggedAgainWhenOnlyTheWALChanges() async throws {
        let home = try makeHome()
        let url = home.appendingPathComponent(".gemini/antigravity-cli/conversations/conv.db")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        let exec = { (sql: String) in XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql) }
        exec("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        exec("CREATE TABLE steps(idx INTEGER, metadata BLOB); CREATE TABLE gen_metadata(idx INTEGER, data BLOB);")
        exec("PRAGMA wal_checkpoint(TRUNCATE);")
        let diagnostics = TokenLedgerDiagnostics()
        let ledger = ledger(home, diagnostics: diagnostics)
        let logged = { diagnostics.messages.filter { $0.contains("conv.db") } }

        exec("INSERT INTO gen_metadata VALUES (1, NULL);")   // only in the -wal
        _ = await ledger.read(calendar: calendar())
        _ = await ledger.read(calendar: calendar())
        XCTAssertEqual(logged().count, 1)

        exec("UPDATE gen_metadata SET idx = 7;")             // the -wal changes, the database file does not
        _ = await ledger.read(calendar: calendar())
        XCTAssertEqual(logged().count, 2)
        XCTAssertTrue(logged().last?.contains("index: 7") ?? false, logged().last ?? "none")
    }

    func testEveryErrorMapsToItsKind() {
        let rows: [(any Error, TokenLedger.ErrorClass)] = [
            (LogLineError.open(errno: ENOENT), .gone),
            (LogLineError.open(errno: ELOOP), .failure(.unsafe)),
            (LogLineError.open(errno: EACCES), .failure(.unreadable)),
            (LogLineError.notRegularFile, .failure(.unsafe)),
            (LogLineError.read(errno: EIO), .failure(.unreadable)),
            (LogLineError.zstd(code: 16), .failure(.tooLarge)),
            (LogLineError.zstd(code: 10), .failure(.unexpectedFormat)),
            (LogLineError.zstdTruncated, .failure(.unexpectedFormat)),
            (LogLineError.zstdOutputLimit(bytes: 1 << 30), .failure(.tooLarge)),
            (LogLineError.zstdContext, .failure(.unreadable)),
            (LogLineError.zstdParameter(code: 42), .failure(.unreadable)),
            (TokenLineError.malformed(line: 3, reason: "x"), .failure(.unexpectedFormat)),
            (AntigravityTokenError.unsafeFile("x.db"), .failure(.unsafe)),
            (AntigravityTokenError.databaseGone, .gone),
            (AntigravityTokenError.copy(errno: EIO), .failure(.unreadable)),
            (AntigravityTokenError.changedDuringCopy, .failure(.changedWhileReading)),
            (AntigravityTokenError.sqlite(stage: "open", code: 14), .failure(.database)),
            (AntigravityTokenError.row(table: "steps", index: 1, reason: "x"), .failure(.unexpectedFormat)),
            (CocoaError(.fileReadUnknown), .failure(.unreadable)),
        ]
        for (error, expected) in rows {
            XCTAssertEqual(TokenLedger.classify(error), expected, "\(error)")
        }
    }
}
