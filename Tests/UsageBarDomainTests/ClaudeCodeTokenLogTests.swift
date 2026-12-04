import Darwin
import Foundation
import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

final class ClaudeCodeTokenLogTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeCodeTokenLogTests-\(UUID().uuidString)")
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

    private func replyLine(
        messageID: String = "msg_1",
        requestID: String? = "req_1",
        timestamp: String = "2026-11-12T01:00:00.000Z",
        input: Int = 0,
        cacheWrite: Int = 0,
        cacheRead: Int = 0,
        output: Int = 0,
        iterationsJSON: String? = nil
    ) -> String {
        let reqPart = requestID.map { "\"requestId\":\"\($0)\"," } ?? ""
        let iterPart = iterationsJSON.map { ",\"iterations\":\($0)" } ?? ""
        return "{\(reqPart)\"timestamp\":\"\(timestamp)\",\"message\":{\"id\":\"\(messageID)\",\"usage\":{\"input_tokens\":\(input),\"cache_creation_input_tokens\":\(cacheWrite),\"cache_read_input_tokens\":\(cacheRead),\"output_tokens\":\(output)\(iterPart)}}}"
    }

    func testCountsFourKindsAndAdvisorItems() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("session.jsonl")
        let line = replyLine(
            input: 3,
            cacheWrite: 5,
            cacheRead: 7,
            output: 11,
            iterationsJSON: "[{\"type\":\"advisor_message\",\"input_tokens\":100,\"output_tokens\":200},{\"type\":\"message\",\"input_tokens\":999,\"output_tokens\":999}]"
        )
        try Data((line + "\n").utf8).write(to: file)

        let replies = try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root))
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(
            replies[0].reply.counts,
            TokenCounts(input: 103, cacheWrite: 5, cacheRead: 7, output: 211, unsplit: 0)
        )
    }

    func testStreamingCopiesKeepTheLast() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("stream.jsonl")
        let l1 = replyLine(messageID: "m1", requestID: "r1", timestamp: "2026-11-12T01:00:00.000Z", output: 10)
        let l2 = replyLine(messageID: "m1", requestID: "r1", timestamp: "2026-11-12T01:00:01.000Z", output: 25)
        try Data((l1 + "\n" + l2 + "\n").utf8).write(to: file)

        let replies = try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root))
        let days = ClaudeCodeTokenLog.merge([replies], calendar: brisbaneCalendar())
        XCTAssertEqual(days.values.reduce(TokenCounts.zero, +).output, 25)
    }

    func testEqualTimeCopyInLaterFileWins() throws {
        let root = try makeTempDir()
        let a = root.appendingPathComponent("a.jsonl")
        let b = root.appendingPathComponent("b.jsonl")
        try Data((replyLine(output: 1) + "\n").utf8).write(to: a)
        try Data((replyLine(output: 2) + "\n").utf8).write(to: b)

        let files = try ClaudeCodeTokenLog.files(root: root)
        let perFile = try files.map { try ClaudeCodeTokenLog.replies(in: $0) }
        let days = ClaudeCodeTokenLog.merge(perFile, calendar: brisbaneCalendar())
        XCTAssertEqual(days.values.reduce(TokenCounts.zero, +).output, 2)
    }

    func testEarlierCopyDoesNotReplaceLater() throws {
        let root = try makeTempDir()
        let a = root.appendingPathComponent("a.jsonl")
        let b = root.appendingPathComponent("b.jsonl")
        try Data((replyLine(timestamp: "2026-11-12T01:00:01.000Z", output: 11) + "\n").utf8).write(to: a)
        try Data((replyLine(timestamp: "2026-11-12T01:00:00.000Z", output: 99) + "\n").utf8).write(to: b)

        let files = try ClaudeCodeTokenLog.files(root: root)
        let perFile = try files.map { try ClaudeCodeTokenLog.replies(in: $0) }
        let days = ClaudeCodeTokenLog.merge(perFile, calendar: brisbaneCalendar())
        XCTAssertEqual(days.values.reduce(TokenCounts.zero, +).output, 11)
    }

    func testMissingRequestIDKeysByMessageID() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("noreq.jsonl")
        let l1 = replyLine(messageID: "m1", requestID: nil, timestamp: "2026-11-12T01:00:00.000Z", output: 4)
        let l2 = replyLine(messageID: "m1", requestID: nil, timestamp: "2026-11-12T01:00:01.000Z", output: 7)
        try Data((l1 + "\n" + l2 + "\n").utf8).write(to: file)

        let replies = try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root))
        let days = ClaudeCodeTokenLog.merge([replies], calendar: brisbaneCalendar())
        XCTAssertEqual(days.values.reduce(TokenCounts.zero, +).output, 7)
    }

    /// Reads two reply lines in one file and returns the merged output total.
    private func mergedOutput(_ l1: String, _ l2: String) throws -> Int {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("pair.jsonl")
        try Data((l1 + "\n" + l2 + "\n").utf8).write(to: file)
        let replies = try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root))
        return ClaudeCodeTokenLog.merge([replies], calendar: brisbaneCalendar()).values.reduce(TokenCounts.zero, +).output
    }

    // "msg_K" and "msg_K" (KELVIN SIGN) are equal as Swift Strings but are different ids, as in reference-days.py.
    func testCanonicallyEquivalentMessageIDsCountTwice() throws {
        XCTAssertEqual(try mergedOutput(
            replyLine(messageID: "msg_K", requestID: "r1", timestamp: "2026-11-12T01:00:00.000Z", output: 10),
            replyLine(messageID: "msg_\\u212A", requestID: "r1", timestamp: "2026-11-12T01:00:01.000Z", output: 25)
        ), 35)
    }

    func testDistinctRequestIDsCountTwice() throws {
        XCTAssertEqual(try mergedOutput(
            replyLine(messageID: "m1", requestID: "r1", timestamp: "2026-11-12T01:00:00.000Z", output: 10),
            replyLine(messageID: "m1", requestID: "r2", timestamp: "2026-11-12T01:00:01.000Z", output: 25)
        ), 35)
        XCTAssertEqual(try mergedOutput(
            replyLine(messageID: "m1", requestID: "req_K", timestamp: "2026-11-12T01:00:00.000Z", output: 10),
            replyLine(messageID: "m1", requestID: "req_\\u212A", timestamp: "2026-11-12T01:00:01.000Z", output: 25)
        ), 35)
    }

    func testReplyIDEqualityIsByteEquality() {
        let s28 = String(repeating: "a", count: 28)
        XCTAssertEqual(ReplyID(s28), ReplyID(s28))
        XCTAssertEqual(ReplyID(""), ReplyID(""))

        // Every inline position must reach the key, interior word boundaries included.
        let base = Array(String(repeating: "a", count: 32).utf8)
        for offset in 0..<32 {
            var changed = base
            changed[offset] = UInt8(ascii: "b")
            XCTAssertNotEqual(ReplyID(String(decoding: base, as: UTF8.self)),
                              ReplyID(String(decoding: changed, as: UTF8.self)), "offset \(offset)")
        }
        var swapped = Array("abcdefghijklmnopqrstuvwxyz012345".utf8)
        let original = String(decoding: swapped, as: UTF8.self)
        swapped.swapAt(7, 8)
        XCTAssertNotEqual(ReplyID(original), ReplyID(String(decoding: swapped, as: UTF8.self)))

        let s32 = String(repeating: "c", count: 32)
        let s36 = String(repeating: "d", count: 36)
        XCTAssertNotEqual(ReplyID("a"), ReplyID("a\u{0}"))
        XCTAssertNotEqual(ReplyID(s32), ReplyID(s32 + "c"))
        XCTAssertNotEqual(ReplyID(s36), ReplyID(String(s36.dropLast()) + "e"))
        XCTAssertNotEqual(ReplyID("msg_K"), ReplyID("msg_\u{212A}"))
    }

    func testReplyIDsUpTo32BytesAreInline() {
        func isInline(_ id: String) -> Bool {
            if case .inline = ReplyID(id) { return true }
            return false
        }
        func storedBytes(_ id: String) -> [UInt8]? {
            if case .bytes(let bytes) = ReplyID(id) { return bytes }
            return nil
        }
        for length in [0, 28, 32] {
            XCTAssertTrue(isInline(String(repeating: "x", count: length)), "\(length) bytes")
        }
        for length in [33, 36] {
            let id = String(repeating: "x", count: length)
            XCTAssertEqual(storedBytes(id), Array(id.utf8), "\(length) bytes")
        }
        // The limit counts UTF-8 bytes, not characters: each "é" is two.
        let accents = String(repeating: "\u{E9}", count: 16)
        XCTAssertTrue(isInline(accents))
        XCTAssertEqual(storedBytes(accents + "x"), Array((accents + "x").utf8))
    }

    func testMissingAndEmptyRequestIDAreDistinctKeys() {
        XCTAssertNotEqual(ClaudeReplyKey(messageID: "m1", requestID: nil),
                          ClaudeReplyKey(messageID: "m1", requestID: ""))
    }

    func testLinkedFolderNotFollowed() throws {
        let root = try makeTempDir()
        let a = root.appendingPathComponent("a")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: a.appendingPathComponent("x.jsonl"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("b"), withDestinationURL: a)

        let files = try ClaudeCodeTokenLog.files(root: root)
        XCTAssertEqual(files.map(\.url.path), [a.appendingPathComponent("x.jsonl").path])
    }

    func testLinkToOutsideFolderNotRead() throws {
        let sandbox = try makeTempDir()
        let root = sandbox.appendingPathComponent("root")
        let outside = sandbox.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: outside.appendingPathComponent("secret.jsonl"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("c"), withDestinationURL: outside)

        let files = try ClaudeCodeTokenLog.files(root: root)
        XCTAssertTrue(files.isEmpty)
    }

    func testLineWithoutReplySkipped() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("user.jsonl")
        let line = #"{"type":"user","toolUseResult":{"usage":{"input_tokens":5}}}"#
        try Data((line + "\n").utf8).write(to: file)

        let replies = try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root))
        XCTAssertTrue(replies.isEmpty)
    }

    func testUnparsableLineThrowsWithLineNumber() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("bad.jsonl")
        let content = """
        {"type":"user"}
        {"type":"user"}
        {"usage":
        """ + "\n"
        try Data(content.utf8).write(to: file)

        XCTAssertThrowsError(try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root))) { error in
            guard case let .malformed(line, _) = error as? TokenLineError else {
                return XCTFail("Expected TokenLineError.malformed, got \(error)")
            }
            XCTAssertEqual(line, 3)
        }
    }

    func testFieldNotAWholeNumberThrows() throws {
        let root = try makeTempDir()
        let badLiterals = ["\"5\"", "1.5", "1.0", "true", "-1"]
        for (idx, literal) in badLiterals.enumerated() {
            let file = root.appendingPathComponent("bad-\(idx).jsonl")
            let line = "{\"timestamp\":\"2026-11-12T01:00:00.000Z\",\"message\":{\"id\":\"m1\",\"usage\":{\"input_tokens\":\(literal),\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":0}}}\n"
            try Data(line.utf8).write(to: file)

            XCTAssertThrowsError(try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root)), "literal \(literal)") { error in
                guard case let .malformed(lineNum, _) = error as? TokenLineError else {
                    return XCTFail("Expected TokenLineError.malformed for \(literal), got \(error)")
                }
                XCTAssertEqual(lineNum, 1)
            }
        }
    }

    func testNullIterationsAccepted() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("null-iter.jsonl")
        let line = replyLine(input: 5, cacheWrite: 1, cacheRead: 2, output: 3, iterationsJSON: "null")
        try Data((line + "\n").utf8).write(to: file)

        let replies = try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root))
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies[0].reply.counts, TokenCounts(input: 5, cacheWrite: 1, cacheRead: 2, output: 3, unsplit: 0))
    }

    func testMissingCacheKeyThrows() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("missing-key.jsonl")
        let line = "{\"timestamp\":\"2026-11-12T01:00:00.000Z\",\"message\":{\"id\":\"m1\",\"usage\":{\"input_tokens\":1,\"cache_creation_input_tokens\":0,\"output_tokens\":2}}}\n"
        try Data(line.utf8).write(to: file)

        XCTAssertThrowsError(try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root))) { error in
            guard case .malformed(line: 1, _) = error as? TokenLineError else {
                return XCTFail("Expected TokenLineError.malformed, got \(error)")
            }
        }
    }

    func testCountAboveLimitThrows() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("overlimit.jsonl")
        let line = replyLine(output: 4_294_967_296)
        try Data((line + "\n").utf8).write(to: file)

        XCTAssertThrowsError(try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root))) { error in
            guard case .malformed(line: 1, _) = error as? TokenLineError else {
                return XCTFail("Expected TokenLineError.malformed, got \(error)")
            }
        }
    }

    func testCombinedCountAboveLimitThrows() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("combined-overlimit.jsonl")
        let line = replyLine(
            input: 4_294_967_295,
            iterationsJSON: "[{\"type\":\"advisor_message\",\"input_tokens\":1,\"output_tokens\":0}]"
        )
        try Data((line + "\n").utf8).write(to: file)

        XCTAssertThrowsError(try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root))) { error in
            guard case .malformed(line: 1, _) = error as? TokenLineError else {
                return XCTFail("Expected TokenLineError.malformed, got \(error)")
            }
        }
    }

    /// Each line breaks one rule, and the read names that rule. Before this test, a check turned into a skip left
    /// every test green (gate mutations T3-usage-not-object to T3-combined-output, 13 Nov).
    func testEachShapeRuleThrowsItsOwnReason() throws {
        let advisorOutput = #"[{"type":"advisor_message","input_tokens":0,"output_tokens":1}]"#
        let cases: [(line: String, reason: String)] = [
            (#"{"timestamp":"2026-11-12T01:00:00.000Z","message":{"id":"msg_1","usage":5}}"#,
             "message.usage is not an object"),
            (replyLine().replacingOccurrences(of: #""id":"msg_1""#, with: #""id":5"#), "message.id is not a string"),
            (#"{"requestId":5,"# + replyLine(requestID: nil).dropFirst(), "requestId is not a string"),
            (replyLine(iterationsJSON: "{}"), "usage.iterations is not an array"),
            (replyLine(iterationsJSON: "[5]"), "usage.iterations item is not an object"),
            (replyLine(output: 4_294_967_295, iterationsJSON: advisorOutput), "combined output_tokens exceeds limit"),
        ]
        let root = try makeTempDir()
        for (index, entry) in cases.enumerated() {
            let file = root.appendingPathComponent("shape-\(index).jsonl")
            try Data((entry.line + "\n").utf8).write(to: file)
            XCTAssertThrowsError(try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root))) { error in
                XCTAssertEqual(error as? TokenLineError, .malformed(line: 1, reason: entry.reason), entry.line)
            }
        }
    }

    func testDuplicateKeyThrows() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("dup.jsonl")
        let line = "{\"timestamp\":\"2026-11-12T01:00:00.000Z\",\"message\":{\"id\":\"m1\",\"usage\":{\"input_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":1,\"output_tokens\":100}}}\n"
        try Data(line.utf8).write(to: file)

        XCTAssertThrowsError(try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root))) { error in
            XCTAssertFalse(error is ReadFailure)
            guard case .malformed(line: 1, _) = error as? TokenLineError else {
                return XCTFail("Expected TokenLineError.malformed, got \(error)")
            }
        }
    }

    func testTimestampWithoutFractionThrows() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("nofrac.jsonl")
        let line = replyLine(timestamp: "2026-11-12T01:00:00Z", output: 1)
        try Data((line + "\n").utf8).write(to: file)

        XCTAssertThrowsError(try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root))) { error in
            guard case .malformed(line: 1, _) = error as? TokenLineError else {
                return XCTFail("Expected TokenLineError.malformed, got \(error)")
            }
        }
    }

    func testUnterminatedLastLineNotCounted() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("unterminated.jsonl")
        let l1 = replyLine(messageID: "m1", output: 5)
        let l2 = replyLine(messageID: "m2", output: 99)
        try Data((l1 + "\n" + l2).utf8).write(to: file)

        let replies = try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root))
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies[0].reply.counts.output, 5)
    }

    func testCopyInResumedFileCountedOnce() throws {
        let root = try makeTempDir()
        let f1 = root.appendingPathComponent("session-1.jsonl")
        let f2 = root.appendingPathComponent("session-2.jsonl")
        let line = replyLine(messageID: "m1", requestID: "r1", output: 17)
        try Data((line + "\n").utf8).write(to: f1)
        try Data((line + "\n").utf8).write(to: f2)

        let files = try ClaudeCodeTokenLog.files(root: root)
        let perFile = try files.map { try ClaudeCodeTokenLog.replies(in: $0) }
        let days = ClaudeCodeTokenLog.merge(perFile, calendar: brisbaneCalendar())
        XCTAssertEqual(days.values.reduce(TokenCounts.zero, +).output, 17)
    }

    func testRootMissingThrows() throws {
        let sandbox = try makeTempDir()
        let missing = sandbox.appendingPathComponent("does-not-exist")

        XCTAssertThrowsError(try ClaudeCodeTokenLog.files(root: missing)) { error in
            XCTAssertEqual(error as? TokenRootError, .missing)
        }
    }

    func testRootThatIsALinkThrowsUnreadable() throws {
        let sandbox = try makeTempDir()
        let real = sandbox.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = sandbox.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        XCTAssertThrowsError(try ClaudeCodeTokenLog.files(root: link)) { error in
            XCTAssertEqual(error as? TokenRootError, .unreadable(errno: ENOTDIR))
        }
    }

    func testUnreadableSubfolderThrowsUnreadable() throws {
        let root = try makeTempDir()
        let sub = root.appendingPathComponent("a")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(sub.path, 0o000), 0)
        defer { _ = chmod(sub.path, 0o700) }

        XCTAssertThrowsError(try ClaudeCodeTokenLog.files(root: root)) { error in
            XCTAssertEqual(error as? TokenRootError, .unreadable(errno: EACCES))
        }
    }

    func testDayIsLocalDay() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("tz.jsonl")
        let line = replyLine(timestamp: "2026-11-12T15:30:00.000Z", output: 12)
        try Data((line + "\n").utf8).write(to: file)

        let replies = try ClaudeCodeTokenLog.replies(in: TokenFile(url: file, root: root))
        let cal = brisbaneCalendar()
        let days = ClaudeCodeTokenLog.merge([replies], calendar: cal)
        let nov13 = cal.date(from: DateComponents(timeZone: cal.timeZone, year: 2026, month: 11, day: 13))!
        XCTAssertEqual(days, [nov13: TokenCounts(output: 12)])
    }
}
