import XCTest
import Darwin
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class FileUsageSampleLogTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        let id = UUID().uuidString
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("FileUsageSampleLogTests-\(id)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    private func makeSample(
        date: Date = Date(timeIntervalSince1970: 1_790_164_800), // 2026-09-23T12:00:00Z
        outcome: String = "live"
    ) throws -> UsageSample {
        let reading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try WindowID(validating: "w1"),
                    pool: try QuotaPool(validating: "p1"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: 25),
                    resetsAt: date.addingTimeInterval(3600)
                )
            ],
            pools: [
                QuotaPoolInfo(pool: try QuotaPool(validating: "p1"), displayName: "Pool")
            ]
        )
        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: try SourceID(validating: "claude.cli"),
            sourceDisplayName: "Claude CLI",
            readAt: date
        )
        return UsageSample(v: 1, t: date, provider: .claude, outcome: outcome, snapshot: snapshot)
    }

    // Test 8: An append writes one line that decodes back to an equal UsageSample, with no line breaks inside it.
    func testAppendWritesSingleLineThatDecodesBack() throws {
        let historyDir = tempDir.appendingPathComponent("history")
        let log = FileUsageSampleLog(directory: historyDir)
        let sample = try makeSample()

        try log.append(sample)

        let dayFileURL = historyDir.appendingPathComponent("samples-2026-09-23.jsonl")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dayFileURL.path))
        guard FileManager.default.fileExists(atPath: dayFileURL.path) else { return }

        let data = try Data(contentsOf: dayFileURL)
        let content = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(content.hasSuffix("\n"), "Sample line must end with a newline")

        let lines = content.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 1, "File must contain exactly one line")
        guard lines.count == 1 else { return }

        let decoder = CacheCoding.decoder()
        let decoded = try XCTUnwrap(try? decoder.decode(UsageSample.self, from: Data(lines[0].utf8)), "Line must decode back to UsageSample")
        XCTAssertEqual(decoded, sample)
    }

    // Test 9: With NSTimeZone.default set to Australia/Brisbane for the test (and restored in defer),
    // first assert as a positive control that TimeZone.current.identifier == "Australia/Brisbane",
    // so a host in UTC cannot make the test vacuous. Then samples at 2026-09-23T13:59:59Z and
    // 2026-09-23T14:00:00Z both land in samples-2026-09-23.jsonl, although Brisbane's date changes at
    // 14:00Z. A sample at 2026-09-24T00:00:00Z lands in samples-2026-09-24.jsonl.
    // Assert the contents, not just the names: decode both files.
    func testDayBoundaryPinnedBrisbaneSeparatesUTC() throws {
        let originalTZ = NSTimeZone.default
        guard let brisbane = TimeZone(identifier: "Australia/Brisbane") else {
            XCTFail("Could not create Australia/Brisbane timezone")
            return
        }
        NSTimeZone.default = brisbane
        defer { NSTimeZone.default = originalTZ }

        // Positive control
        XCTAssertEqual(TimeZone.current.identifier, "Australia/Brisbane")

        let historyDir = tempDir.appendingPathComponent("history")
        let log = FileUsageSampleLog(directory: historyDir)

        // 2026-09-23T13:59:59Z
        let t1 = Date(timeIntervalSince1970: 1_790_171_999)
        let s1 = try makeSample(date: t1)
        // 2026-09-23T14:00:00Z
        let t2 = Date(timeIntervalSince1970: 1_790_172_000)
        let s2 = try makeSample(date: t2)
        // 2026-09-24T00:00:00Z
        let t3 = Date(timeIntervalSince1970: 1_790_208_000)
        let s3 = try makeSample(date: t3)

        try log.append(s1)
        try log.append(s2)
        try log.append(s3)

        let file23 = historyDir.appendingPathComponent("samples-2026-09-23.jsonl")
        let file24 = historyDir.appendingPathComponent("samples-2026-09-24.jsonl")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file23.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file24.path))
        guard FileManager.default.fileExists(atPath: file23.path), FileManager.default.fileExists(atPath: file24.path) else { return }

        let decoder = CacheCoding.decoder()

        // Assert Sep 23 file contents
        let content23 = try String(contentsOf: file23, encoding: .utf8)
        let lines23 = content23.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines23.count, 2, "Sep 23 file must contain exactly 2 records")
        guard lines23.count == 2 else { return }
        let dec23_0 = try XCTUnwrap(try? decoder.decode(UsageSample.self, from: Data(lines23[0].utf8)), "Sep 23 line 0 must decode")
        let dec23_1 = try XCTUnwrap(try? decoder.decode(UsageSample.self, from: Data(lines23[1].utf8)), "Sep 23 line 1 must decode")
        XCTAssertEqual(dec23_0.t, t1)
        XCTAssertEqual(dec23_1.t, t2)

        // Assert Sep 24 file contents
        let content24 = try String(contentsOf: file24, encoding: .utf8)
        let lines24 = content24.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines24.count, 1, "Sep 24 file must contain exactly 1 record")
        guard lines24.count == 1 else { return }
        let dec24_0 = try XCTUnwrap(try? decoder.decode(UsageSample.self, from: Data(lines24[0].utf8)), "Sep 24 line 0 must decode")
        XCTAssertEqual(dec24_0.t, t3)
    }

    // Test 10: Retention: a new day file removes a matching regular file one day past 13 months. It keeps a matching
    // file exactly 13 months older, one the old 40-day limit would have removed, a non-matching file, a later-dated
    // file, and a directory named samples-<old date>.jsonl holding a sentinel file.
    func testRetentionPrunesMatchingRegularFilesOlderThan13Months() throws {
        let historyDir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)

        let filePast13Months = historyDir.appendingPathComponent("samples-2025-08-22.jsonl")
        try "past".write(to: filePast13Months, atomically: true, encoding: .utf8)

        let file13MonthsOlder = historyDir.appendingPathComponent("samples-2025-08-23.jsonl")
        try "13 months".write(to: file13MonthsOlder, atomically: true, encoding: .utf8)

        let file41DaysOlder = historyDir.appendingPathComponent("samples-2026-08-13.jsonl")
        try "41 days".write(to: file41DaysOlder, atomically: true, encoding: .utf8)

        let nonMatchingFile = historyDir.appendingPathComponent("other.txt")
        try "nonmatching".write(to: nonMatchingFile, atomically: true, encoding: .utf8)

        let laterDatedFile = historyDir.appendingPathComponent("samples-2026-09-25.jsonl")
        try "later".write(to: laterDatedFile, atomically: true, encoding: .utf8)

        // Directory named samples-2025-08-10.jsonl holding a sentinel file. It is past 13 months, so only its being a
        // directory saves it.
        let oldDir = historyDir.appendingPathComponent("samples-2025-08-10.jsonl")
        try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
        let sentinelFile = oldDir.appendingPathComponent("sentinel.txt")
        try "sentinel".write(to: sentinelFile, atomically: true, encoding: .utf8)

        let log = FileUsageSampleLog(directory: historyDir)
        let sample = try makeSample(date: Date(timeIntervalSince1970: 1_790_164_800)) // 2026-09-23T12:00:00Z
        try log.append(sample)

        XCTAssertFalse(FileManager.default.fileExists(atPath: filePast13Months.path), "File past 13 months must be pruned")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file13MonthsOlder.path), "File exactly 13 months older must be kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file41DaysOlder.path), "File past the old 40-day limit must be kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: nonMatchingFile.path), "Non-matching file must be kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: laterDatedFile.path), "Later dated file must be kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldDir.path), "Directory must never be deleted by retention")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelFile.path), "Sentinel in directory must still exist")
    }

    /// Why 13 calendar months (plan 2027-01-01-keep-history-13-months.md). On 1 March the whole of the February a year
    /// before is still there. That is 393 days here, so a fixed count of days would keep too much or too little. On
    /// 31 March the month 13 back has no 31st, and its last day is kept.
    func testRetentionKeepsTheWholeOfTheSameMonthAYearBefore() throws {
        let cases = [
            (newDay: "2027-03-01", kept: "2026-02-01", pruned: "2026-01-31"),
            (newDay: "2027-03-31", kept: "2026-02-28", pruned: "2026-02-27"),
        ]
        for (newDay, kept, pruned) in cases {
            let historyDir = tempDir.appendingPathComponent("history-\(newDay)")
            try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
            let keptFile = historyDir.appendingPathComponent("samples-\(kept).jsonl")
            let prunedFile = historyDir.appendingPathComponent("samples-\(pruned).jsonl")
            try "kept".write(to: keptFile, atomically: true, encoding: .utf8)
            try "pruned".write(to: prunedFile, atomically: true, encoding: .utf8)

            let noon = try XCTUnwrap(ISO8601DateFormatter().date(from: "\(newDay)T12:00:00Z"))
            try FileUsageSampleLog(directory: historyDir).append(try makeSample(date: noon))

            XCTAssertTrue(FileManager.default.fileExists(atPath: keptFile.path), "\(kept) must be kept on \(newDay)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: prunedFile.path), "\(pruned) must be pruned on \(newDay)")
        }
    }

    // Test 12: A symlinked root: the append throws, nothing is written through it, and a sentinel in its target is untouched.
    func testSymlinkedRootThrowsAndDoesNotTouchTarget() throws {
        let targetDir = tempDir.appendingPathComponent("targetDir")
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let sentinel = targetDir.appendingPathComponent("sentinel.txt")
        try "sentinel".write(to: sentinel, atomically: true, encoding: .utf8)

        let linkDir = tempDir.appendingPathComponent("linkDir")
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: targetDir)

        let log = FileUsageSampleLog(directory: linkDir)
        let sample = try makeSample()

        XCTAssertThrowsError(try log.append(sample))

        let targetEntries = try FileManager.default.contentsOfDirectory(atPath: targetDir.path)
        XCTAssertEqual(targetEntries, ["sentinel.txt"], "Target directory must remain untouched")
    }

    // Test 13: A symlinked day file: the append throws, and the link's target is unchanged.
    func testSymlinkedDayFileThrowsAndDoesNotModifyTarget() throws {
        let historyDir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)

        let targetFile = tempDir.appendingPathComponent("target.txt")
        try "initial content".write(to: targetFile, atomically: true, encoding: .utf8)

        let dayFileLink = historyDir.appendingPathComponent("samples-2026-09-23.jsonl")
        try FileManager.default.createSymbolicLink(at: dayFileLink, withDestinationURL: targetFile)

        let log = FileUsageSampleLog(directory: historyDir)
        let sample = try makeSample()

        XCTAssertThrowsError(try log.append(sample))

        let targetContent = try String(contentsOf: targetFile, encoding: .utf8)
        XCTAssertEqual(targetContent, "initial content", "Symlinked target file must remain unmodified")
    }

    // Test 14: A pre-existing day file at 0644 is 0600 after an append; new files and the directory get SecureFileStore's modes.
    func testPreExistingDayFileModeHardenedTo0600() throws {
        let historyDir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)

        let dayFile = historyDir.appendingPathComponent("samples-2026-09-23.jsonl")
        try "initial line\n".write(to: dayFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dayFile.path)

        let log = FileUsageSampleLog(directory: historyDir)
        let sample = try makeSample()
        try log.append(sample)

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: dayFile.path)
        let filePerms = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(filePerms, 0o600, "Day file permissions must be hardened to 0600")

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: historyDir.path)
        let dirPerms = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(dirPerms, 0o700, "Directory permissions must be 0700")
    }

    // Test 15: A day file ending without \n: after an append, the new record decodes on its own line.
    func testTailWithoutNewlineIsRepairedBeforeNewRecord() throws {
        let historyDir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)

        let dayFile = historyDir.appendingPathComponent("samples-2026-09-23.jsonl")
        // Unterminated line
        try "{\"corrupt\":true}".write(to: dayFile, atomically: true, encoding: .utf8)

        let log = FileUsageSampleLog(directory: historyDir)
        let sample = try makeSample()
        try log.append(sample)

        let content = try String(contentsOf: dayFile, encoding: .utf8)
        let lines = content.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 2, "Repaired file must contain exactly 2 lines")
        guard lines.count == 2 else { return }
        XCTAssertEqual(lines[0], "{\"corrupt\":true}")

        let decoder = CacheCoding.decoder()
        let decoded = try XCTUnwrap(try? decoder.decode(UsageSample.self, from: Data(lines[1].utf8)), "Line 2 must decode cleanly")
        XCTAssertEqual(decoded, sample)
    }

    // Test 16: An append whose day-file path is occupied by a directory throws: open(2) fails with EISDIR.
    // Assert the thrown error, and that the directory is unchanged.
    func testDirectoryAtDayFilePathThrowsEISDIRAndLeavesDirectoryUnchanged() throws {
        let historyDir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)

        let dayFileAsDir = historyDir.appendingPathComponent("samples-2026-09-23.jsonl")
        try FileManager.default.createDirectory(at: dayFileAsDir, withIntermediateDirectories: true)
        let sentinel = dayFileAsDir.appendingPathComponent("sentinel.txt")
        try "sentinel in dir".write(to: sentinel, atomically: true, encoding: .utf8)

        let log = FileUsageSampleLog(directory: historyDir)
        let sample = try makeSample()

        XCTAssertThrowsError(try log.append(sample)) { error in
            guard let posixError = error as? POSIXError else {
                XCTFail("Expected POSIXError, got \(error)")
                return
            }
            XCTAssertEqual(posixError.code, .EISDIR, "Expected EISDIR error")
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path), "Directory contents must remain unchanged")
    }

    // Test 18 (FIFO-at-day-path, Amendment v2.3): A FIFO at the day-file path makes the append throw promptly;
    // bounded with a timeout so a regression fails rather than hangs the test suite.
    func testFIFOAtDayFilePathThrowsPromptlyWithoutBlocking() throws {
        let historyDir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)

        let dayFIFO = historyDir.appendingPathComponent("samples-2026-09-23.jsonl")
        XCTAssertEqual(mkfifo(dayFIFO.path, 0o600), 0, "mkfifo must succeed")

        let log = FileUsageSampleLog(directory: historyDir)
        let sample = try makeSample()

        let expectation = expectation(description: "FIFO append throws promptly")
        DispatchQueue.global().async {
            do {
                try log.append(sample)
                XCTFail("Expected FIFO append to throw")
            } catch let posixError as POSIXError {
                XCTAssertEqual(posixError.code, .EFTYPE, "Expected EFTYPE (non-regular file)")
            } catch {
                XCTFail("Expected POSIXError, got \(error)")
            }
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 2.0)
    }

    // Test 19 (23 Sep 2026): A FIFO at the day path must be refused with EFTYPE before fchmod is called,
    // so an existing node's mode (e.g. 0644) is not modified before type verification.
    func testFIFOAtDayFilePathPreservesExistingMode() throws {
        let historyDir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)

        let dayFIFO = historyDir.appendingPathComponent("samples-2026-09-23.jsonl")
        XCTAssertEqual(mkfifo(dayFIFO.path, 0o644), 0, "mkfifo must succeed with mode 0644")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dayFIFO.path)

        var initialSt = stat()
        XCTAssertEqual(stat(dayFIFO.path, &initialSt), 0, "stat must succeed on FIFO before append")
        XCTAssertEqual(initialSt.st_mode & 0o777, 0o644, "FIFO starting mode must be 0644 before append")

        let log = FileUsageSampleLog(directory: historyDir)
        let sample = try makeSample()

        XCTAssertThrowsError(try log.append(sample)) { error in
            guard let posixError = error as? POSIXError else {
                XCTFail("Expected POSIXError, got \(error)")
                return
            }
            XCTAssertEqual(posixError.code, .EFTYPE, "Expected EFTYPE (non-regular file)")
        }

        var st = stat()
        XCTAssertEqual(stat(dayFIFO.path, &st), 0, "stat must succeed on FIFO")
        let mode = st.st_mode & 0o777
        XCTAssertEqual(mode, 0o644, "FIFO mode must remain 0644, not be changed to 0600 by fchmod before type check")
    }
}
