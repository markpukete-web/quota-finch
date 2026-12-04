import Foundation
import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

final class CodexTokenLogTests: XCTestCase {
    private var codexSessionFixtureURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/tokens/codex-session.jsonl.zst")
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexTokenLogTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func brisbaneCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Australia/Brisbane")!
        return cal
    }

    private func tokenCountLine(
        timestamp: String = "2026-11-01T00:00:00.000Z",
        totalTokens: Int,
        lastInput: Int,
        lastCached: Int = 0,
        lastOutput: Int,
        lastTotal: Int
    ) -> String {
        "{\"timestamp\":\"\(timestamp)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":0,\"cached_input_tokens\":0,\"output_tokens\":0,\"total_tokens\":\(totalTokens)},\"last_token_usage\":{\"input_tokens\":\(lastInput),\"cached_input_tokens\":\(lastCached),\"output_tokens\":\(lastOutput),\"total_tokens\":\(lastTotal)}}}}"
    }

    private func recordLine(
        timestamp: String = "2026-11-01T00:00:00.000Z",
        responseID: String = "resp_1",
        input: Int = 0,
        cached: Int = 0,
        output: Int = 0,
        total: Int,
        cacheWriteLiteral: String? = nil
    ) -> String {
        let cwPart = cacheWriteLiteral.map { ",\"cache_write_input_tokens\":\($0)" } ?? ""
        return "{\"timestamp\":\"\(timestamp)\",\"type\":\"token_usage_record\",\"payload\":{\"response_id\":\"\(responseID)\",\"usage\":{\"input_tokens\":\(input),\"cached_input_tokens\":\(cached),\"output_tokens\":\(output),\"total_tokens\":\(total)\(cwPart)}}}"
    }

    private func readSingleTotal(_ lines: [String]) throws -> Int {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("rollout-test.jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        let read = try CodexTokenLog.read(TokenFile(url: file, root: root))
        let merge = CodexTokenLog.merge([read], calendar: brisbaneCalendar())
        return merge.days.values.reduce(TokenCounts.zero, +).total
    }

    private func readSingleMerge(_ lines: [String]) throws -> CodexMerge {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("rollout-test.jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        let read = try CodexTokenLog.read(TokenFile(url: file, root: root))
        return CodexTokenLog.merge([read], calendar: brisbaneCalendar())
    }

    func testRecordsCountedAndRisesIgnoredAfterFirstRecord() throws {
        let total = try readSingleTotal([
            tokenCountLine(totalTokens: 100, lastInput: 100, lastOutput: 0, lastTotal: 100),
            recordLine(responseID: "r1", input: 50, total: 50),
            tokenCountLine(totalTokens: 150, lastInput: 50, lastOutput: 0, lastTotal: 50),
        ])
        XCTAssertEqual(total, 150)
    }

    func testRisesBeforeFirstRecordCounted() throws {
        let total = try readSingleTotal([
            tokenCountLine(totalTokens: 10, lastInput: 10, lastOutput: 0, lastTotal: 10),
            tokenCountLine(totalTokens: 30, lastInput: 20, lastOutput: 0, lastTotal: 20),
            recordLine(responseID: "r1", input: 5, total: 5),
        ])
        XCTAssertEqual(total, 35)
    }

    func testRepeatedTotalNotCounted() throws {
        let total = try readSingleTotal([
            tokenCountLine(totalTokens: 100, lastInput: 100, lastOutput: 0, lastTotal: 100),
            tokenCountLine(totalTokens: 100, lastInput: 100, lastOutput: 0, lastTotal: 100),
            tokenCountLine(totalTokens: 150, lastInput: 50, lastOutput: 0, lastTotal: 50),
        ])
        XCTAssertEqual(total, 150)
    }

    func testChildFirstEventCountsOwnUsage() throws {
        let total = try readSingleTotal([
            tokenCountLine(totalTokens: 1_000, lastInput: 40, lastOutput: 0, lastTotal: 40),
        ])
        XCTAssertEqual(total, 40)
    }

    func testDropThenRiseCountsTheRise() throws {
        let total = try readSingleTotal([
            tokenCountLine(totalTokens: 500, lastInput: 500, lastOutput: 0, lastTotal: 500),
            tokenCountLine(totalTokens: 300, lastInput: 0, lastOutput: 0, lastTotal: 0),
            tokenCountLine(totalTokens: 400, lastInput: 100, lastOutput: 0, lastTotal: 100),
        ])
        XCTAssertEqual(total, 600)
    }

    func testRiseWhoseDeltaDiffersFromLastThrows() throws {
        XCTAssertThrowsError(try readSingleTotal([
            tokenCountLine(totalTokens: 100, lastInput: 100, lastOutput: 0, lastTotal: 100),
            tokenCountLine(totalTokens: 150, lastInput: 40, lastOutput: 0, lastTotal: 40),
        ])) { error in
            guard case .malformed(line: 2, _) = error as? TokenLineError else {
                return XCTFail("Expected malformed on line 2, got \(error)")
            }
        }
    }

    func testCompactionRecordCounted() throws {
        let total = try readSingleTotal([
            recordLine(responseID: "r_compact", input: 12, output: 8, total: 20),
            #"{"timestamp":"2026-11-01T00:00:01.000Z","type":"compacted","payload":{}}"#,
        ])
        XCTAssertEqual(total, 20)
    }

    func testInputZeroGoesToUnsplit() throws {
        let merge = try readSingleMerge([
            recordLine(responseID: "r1", input: 0, cached: 0, output: 5, total: 105),
        ])
        let counts = merge.days.values.reduce(TokenCounts.zero, +)
        XCTAssertEqual(counts, TokenCounts(input: 0, cacheWrite: 0, cacheRead: 0, output: 5, unsplit: 100))
    }

    func testSplitOfABlock() throws {
        let merge = try readSingleMerge([
            recordLine(responseID: "r1", input: 100, cached: 60, output: 7, total: 107),
        ])
        let counts = merge.days.values.reduce(TokenCounts.zero, +)
        XCTAssertEqual(counts, TokenCounts(input: 40, cacheWrite: 0, cacheRead: 60, output: 7, unsplit: 0))
    }

    func testCachedAboveInputThrows() throws {
        XCTAssertThrowsError(try readSingleTotal([
            recordLine(responseID: "r1", input: 10, cached: 11, output: 0, total: 10),
        ])) { error in
            guard case .malformed(line: 1, _) = error as? TokenLineError else {
                return XCTFail("Expected malformed, got \(error)")
            }
        }
    }

    func testTotalBelowInputPlusOutputThrows() throws {
        XCTAssertThrowsError(try readSingleTotal([
            recordLine(responseID: "r1", input: 10, cached: 0, output: 5, total: 14),
        ])) { error in
            guard case .malformed(line: 1, _) = error as? TokenLineError else {
                return XCTFail("Expected malformed, got \(error)")
            }
        }
    }

    func testMissingTimestampThrows() throws {
        let bad = #"{"type":"token_usage_record","payload":{"response_id":"r1","usage":{"input_tokens":1,"cached_input_tokens":0,"output_tokens":2,"total_tokens":3}}}"#
        XCTAssertThrowsError(try readSingleTotal([bad])) { error in
            guard case .malformed(line: 1, _) = error as? TokenLineError else {
                return XCTFail("Expected malformed, got \(error)")
            }
        }
    }

    func testCacheWriteNonZeroThrows() throws {
        XCTAssertThrowsError(try readSingleTotal([
            recordLine(responseID: "r1", input: 1, output: 2, total: 3, cacheWriteLiteral: "5"),
        ])) { error in
            guard case .malformed(line: 1, _) = error as? TokenLineError else {
                return XCTFail("Expected malformed, got \(error)")
            }
        }

        let okTotal = try readSingleTotal([
            recordLine(responseID: "r1", input: 1, output: 2, total: 3, cacheWriteLiteral: "0"),
        ])
        XCTAssertEqual(okTotal, 3)
    }

    func testCountAboveLimitThrows() throws {
        XCTAssertThrowsError(try readSingleTotal([
            recordLine(responseID: "r1", input: 0, output: 4_294_967_296, total: 4_294_967_296),
        ])) { error in
            guard case .malformed(line: 1, _) = error as? TokenLineError else {
                return XCTFail("Expected malformed, got \(error)")
            }
        }
    }

    /// The input cap has a second layer: total_tokens has its own cap and must cover input plus output. The gate
    /// mutates both together (row T4-per-call-limit, 13 Nov).
    func testInputAboveLimitThrows() throws {
        XCTAssertThrowsError(try readSingleTotal([
            recordLine(responseID: "r1", input: 4_294_967_296, total: 4_294_967_296),
        ])) { error in
            XCTAssertEqual(error as? TokenLineError, .malformed(line: 1, reason: "invalid usage token counts"))
        }
    }

    func testDuplicateKeyThrows() throws {
        let dup = #"{"timestamp":"2026-11-01T00:00:00.000Z","type":"token_usage_record","payload":{"response_id":"r1","usage":{"input_tokens":1,"input_tokens":2,"cached_input_tokens":0,"output_tokens":0,"total_tokens":2}}}"#
        XCTAssertThrowsError(try readSingleTotal([dup])) { error in
            XCTAssertFalse(error is ReadFailure)
            guard case .malformed(line: 1, _) = error as? TokenLineError else {
                return XCTFail("Expected malformed, got \(error)")
            }
        }
    }

    func testReceiptWithoutResponseIDThrows() throws {
        let bad = #"{"timestamp":"2026-11-01T00:00:00.000Z","type":"token_usage_record","payload":{"usage":{"input_tokens":1,"cached_input_tokens":0,"output_tokens":0,"total_tokens":1}}}"#
        XCTAssertThrowsError(try readSingleTotal([bad])) { error in
            guard case .malformed(line: 1, _) = error as? TokenLineError else {
                return XCTFail("Expected malformed, got \(error)")
            }
        }
    }

    /// Each line breaks one rule, and the read names that rule. Before this test, a check turned into a skip left
    /// every test green (gate mutations T4-payload-not-object to T4-last-usage, 13 Nov).
    func testEachShapeRuleThrowsItsOwnReason() throws {
        let head = #"{"timestamp":"2026-11-01T00:00:00.000Z","type":"#
        let cases: [(line: String, reason: String)] = [
            (head + #""token_usage_record","payload":5}"#, "payload is not an object"),
            (head + #""token_usage_record","payload":{"response_id":"r1","usage":5}}"#, "payload.usage is not an object"),
            (head + #""event_msg","payload":{"type":"token_count","info":{"last_token_usage":{}}}}"#,
             "invalid payload.info.total_token_usage"),
            (head + #""event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":5}}}}"#,
             "missing payload.info.last_token_usage"),
        ]
        for entry in cases {
            XCTAssertThrowsError(try readSingleTotal([entry.line])) { error in
                XCTAssertEqual(error as? TokenLineError, .malformed(line: 1, reason: entry.reason), entry.line)
            }
        }
    }

    func testNullInfoSkipped() throws {
        let nullInfo = #"{"timestamp":"2026-11-01T00:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":null}}"#
        let total = try readSingleTotal([
            nullInfo,
            recordLine(responseID: "r1", input: 4, total: 4),
        ])
        XCTAssertEqual(total, 4)
    }

    func testRepeatedReceiptInOneFileCountedOnce() throws {
        let rec = recordLine(responseID: "r1", input: 7, total: 7)
        let total = try readSingleTotal([rec, rec])
        XCTAssertEqual(total, 7)
    }

    func testSameReceiptInTwoFilesCountedOnce() throws {
        let root = try makeTempDir()
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let a = sessions.appendingPathComponent("rollout-a.jsonl")
        let b = sessions.appendingPathComponent("rollout-b.jsonl")
        let rec = recordLine(responseID: "r1", output: 9, total: 9) + "\n"
        try Data(rec.utf8).write(to: a)
        try Data(rec.utf8).write(to: b)

        let files = try CodexTokenLog.files(codexHome: root)
        let reads = try files.map { try CodexTokenLog.read($0) }
        let merge = CodexTokenLog.merge(reads, calendar: brisbaneCalendar())
        XCTAssertTrue(merge.conflictedFiles.isEmpty)
        XCTAssertEqual(merge.days.values.reduce(TokenCounts.zero, +).total, 9)
    }

    func testConflictingReceiptsFailBothFiles() throws {
        let root = try makeTempDir()
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let a = sessions.appendingPathComponent("rollout-a.jsonl")
        let b = sessions.appendingPathComponent("rollout-b.jsonl")
        try Data((
            recordLine(responseID: "shared", output: 1, total: 1) + "\n" +
            recordLine(responseID: "only_a", output: 10, total: 10) + "\n"
        ).utf8).write(to: a)
        try Data((
            recordLine(responseID: "shared", output: 2, total: 2) + "\n" +
            recordLine(responseID: "only_b", output: 20, total: 20) + "\n"
        ).utf8).write(to: b)

        let files = try CodexTokenLog.files(codexHome: root)
        let reads = try files.map { try CodexTokenLog.read($0) }
        let merge = CodexTokenLog.merge(reads, calendar: brisbaneCalendar())
        XCTAssertEqual(merge.conflictedFiles, [0, 1])
        XCTAssertTrue(merge.days.isEmpty)
    }

    func testConflictByTimeAlone() throws {
        let root = try makeTempDir()
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let a = sessions.appendingPathComponent("rollout-a.jsonl")
        let b = sessions.appendingPathComponent("rollout-b.jsonl")
        try Data((recordLine(timestamp: "2026-11-01T00:00:00.000Z", responseID: "shared", output: 1, total: 1) + "\n").utf8).write(to: a)
        try Data((recordLine(timestamp: "2026-11-01T00:00:01.000Z", responseID: "shared", output: 1, total: 1) + "\n").utf8).write(to: b)

        let files = try CodexTokenLog.files(codexHome: root)
        let reads = try files.map { try CodexTokenLog.read($0) }
        let merge = CodexTokenLog.merge(reads, calendar: brisbaneCalendar())
        XCTAssertEqual(merge.conflictedFiles, [0, 1])
        XCTAssertTrue(merge.days.isEmpty)
    }

    func testCleanCopyKeptWhenFirstCopyFileConflicts() throws {
        let root = try makeTempDir()
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let a = sessions.appendingPathComponent("rollout-a.jsonl")
        let b = sessions.appendingPathComponent("rollout-b.jsonl")
        let c = sessions.appendingPathComponent("rollout-c.jsonl")

        try Data((
            recordLine(responseID: "X", output: 1, total: 1) + "\n" +
            recordLine(responseID: "Y", output: 5, total: 5) + "\n"
        ).utf8).write(to: a)
        try Data((recordLine(responseID: "X", output: 2, total: 2) + "\n").utf8).write(to: b)
        try Data((recordLine(responseID: "Y", output: 5, total: 5) + "\n").utf8).write(to: c)

        let files = try CodexTokenLog.files(codexHome: root)
        let reads = try files.map { try CodexTokenLog.read($0) }
        let merge = CodexTokenLog.merge(reads, calendar: brisbaneCalendar())
        XCTAssertEqual(merge.conflictedFiles, [0, 1])
        XCTAssertEqual(merge.days.values.reduce(TokenCounts.zero, +).total, 5)
    }

    func testZstSessionRead() throws {
        let root = try makeTempDir()
        let folder = root.appendingPathComponent("sessions/2026/11/01")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dest = folder.appendingPathComponent("rollout-fixture.jsonl.zst")
        try FileManager.default.copyItem(at: codexSessionFixtureURL, to: dest)

        let files = try CodexTokenLog.files(codexHome: root)
        XCTAssertEqual(files.map(\.url.path), [dest.path])
        let reads = try files.map { try CodexTokenLog.read($0) }
        let merge = CodexTokenLog.merge(reads, calendar: brisbaneCalendar())
        XCTAssertEqual(merge.days.values.reduce(TokenCounts.zero, +).total, 35)
    }

    func testPlainCopyWinsOverZst() throws {
        let root = try makeTempDir()
        let folder = root.appendingPathComponent("sessions/2026/11/01")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let plain = folder.appendingPathComponent("rollout-fixture.jsonl")
        let zst = folder.appendingPathComponent("rollout-fixture.jsonl.zst")
        try Data((recordLine(responseID: "r_plain", output: 7, total: 7) + "\n").utf8).write(to: plain)
        try FileManager.default.copyItem(at: codexSessionFixtureURL, to: zst)

        let files = try CodexTokenLog.files(codexHome: root)
        XCTAssertEqual(files.map(\.url.path), [plain.path])
        let reads = try files.map { try CodexTokenLog.read($0) }
        let merge = CodexTokenLog.merge(reads, calendar: brisbaneCalendar())
        XCTAssertEqual(merge.days.values.reduce(TokenCounts.zero, +).total, 7)
    }

    func testSameNameInOtherFolderBothRead() throws {
        let root = try makeTempDir()
        let sFolder = root.appendingPathComponent("sessions/a")
        let aFolder = root.appendingPathComponent("archived_sessions")
        try FileManager.default.createDirectory(at: sFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: aFolder, withIntermediateDirectories: true)
        let f1 = sFolder.appendingPathComponent("rollout-x.jsonl")
        let f2 = aFolder.appendingPathComponent("rollout-x.jsonl.zst")
        try Data((recordLine(responseID: "r1", total: 1) + "\n").utf8).write(to: f1)
        try FileManager.default.copyItem(at: codexSessionFixtureURL, to: f2)

        let files = try CodexTokenLog.files(codexHome: root)
        XCTAssertEqual(files.map(\.url.path), [f2.path, f1.path].sorted())
    }

    func testOnlyRolloutFilesRead() throws {
        let root = try makeTempDir()
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: sessions.appendingPathComponent("history.jsonl"))
        try Data("{}".utf8).write(to: sessions.appendingPathComponent("session_index.jsonl"))
        try Data("{}".utf8).write(to: sessions.appendingPathComponent("rollout-x.jsonl.zst.tmp"))
        let valid = sessions.appendingPathComponent("rollout-valid.jsonl")
        try Data("{}".utf8).write(to: valid)

        let files = try CodexTokenLog.files(codexHome: root)
        XCTAssertEqual(files.map(\.url.path), [valid.path])
    }

    func testNoFoldersThrowsMissing() throws {
        let root = try makeTempDir()
        XCTAssertThrowsError(try CodexTokenLog.files(codexHome: root)) { error in
            XCTAssertEqual(error as? TokenRootError, .missing)
        }
    }

    func testArchivedOnlyIsRead() throws {
        let root = try makeTempDir()
        let archived = root.appendingPathComponent("archived_sessions")
        try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
        let dest = archived.appendingPathComponent("rollout-arch.jsonl.zst")
        try FileManager.default.copyItem(at: codexSessionFixtureURL, to: dest)

        let files = try CodexTokenLog.files(codexHome: root)
        XCTAssertEqual(files.map(\.url.path), [dest.path])
        let reads = try files.map { try CodexTokenLog.read($0) }
        let merge = CodexTokenLog.merge(reads, calendar: brisbaneCalendar())
        XCTAssertEqual(merge.days.values.reduce(TokenCounts.zero, +).total, 35)
    }
}
