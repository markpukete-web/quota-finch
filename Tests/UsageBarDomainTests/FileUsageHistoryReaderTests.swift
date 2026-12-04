import XCTest
import Darwin
import os
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class FileUsageHistoryReaderTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        let id = UUID().uuidString
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("FileUsageHistoryReaderTests-\(id)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    private func makeSample(
        t: Date,
        provider: ProviderID = .claude,
        outcome: String = UsageSample.liveOutcome
    ) throws -> UsageSample {
        let snap: ProviderSnapshot?
        if outcome == UsageSample.liveOutcome {
            let pool = try QuotaPool(validating: "\(provider.rawValue).pool")
            let win = try UsageWindow(
                id: try WindowID(validating: "\(provider.rawValue).5h"),
                pool: pool,
                period: .session,
                displayLabel: "5h",
                used: try Percentage(used: 10),
                resetsAt: t.addingTimeInterval(3600)
            )
            snap = ProviderSnapshot(
                provider: provider,
                reading: ProviderReading(
                    windows: [win],
                    pools: [QuotaPoolInfo(pool: pool, displayName: "Pool")]
                ),
                source: try SourceID(validating: "\(provider.rawValue).test"),
                sourceDisplayName: "Test",
                readAt: t
            )
        } else {
            snap = nil
        }
        return UsageSample(v: 1, t: t, provider: provider, outcome: outcome, snapshot: snap)
    }

    private func writeSampleLine(_ sample: UsageSample, to fileURL: URL) throws {
        let encoder = CacheCoding.encoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(sample)
        data.append(0x0A)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let handle = try FileHandle(forWritingTo: fileURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            try handle.close()
        } else {
            try data.write(to: fileURL)
        }
    }

    private func readerWithListingEnd(directory: URL, error: Int32) -> FileUsageHistoryReader {
        let expectedName = "samples-2026-09-28.jsonl"
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let readEntry: @Sendable (UnsafeMutablePointer<DIR>) -> UnsafeMutablePointer<dirent>? = { dirp in
            let call = calls.withLock { count in
                defer { count += 1 }
                return count
            }
            if call == 0 {
                while let entry = Darwin.readdir(dirp) {
                    let name = withUnsafeBytes(of: entry.pointee.d_name) { ptr in
                        String(cString: ptr.baseAddress!.assumingMemoryBound(to: CChar.self))
                    }
                    if name == expectedName { return entry }
                }
            }
            errno = error
            return nil
        }
        return FileUsageHistoryReader(directory: directory, stageHook: nil, readEntry: readEntry)
    }

    // F1. A failed directory listing invalidates the whole listing, including earlier entries.
    func testListingErrorAfterAValidEntryIsUnreadable() throws {
        let dir = tempDir.appendingPathComponent("listing-error")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let now = ISO8601DateFormatter().date(from: "2026-09-28T12:00:00Z")!
        try FileUsageSampleLog(directory: dir).append(try makeSample(t: now))

        let reader = readerWithListingEnd(directory: dir, error: EIO)
        let read = reader.read(span: .day, now: now)

        XCTAssertEqual(read.folder, .unreadable)
        XCTAssertTrue(read.samples.isEmpty, "A partial listing must not supply samples")
    }

    func testCleanEndOfListingIsNotAnError() throws {
        let dir = tempDir.appendingPathComponent("listing-clean-end")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let now = ISO8601DateFormatter().date(from: "2026-09-28T12:00:00Z")!
        let sample = try makeSample(t: now)
        try FileUsageSampleLog(directory: dir).append(sample)

        let reader = readerWithListingEnd(directory: dir, error: 0)
        let read = reader.read(span: .day, now: now)

        XCTAssertEqual(read.folder, .present)
        XCTAssertEqual(read.samples, [sample])
    }

    // 1. testMissingFolderIsMissingAndStaysMissing
    func testMissingFolderIsMissingAndStaysMissing() {
        let missing = tempDir.appendingPathComponent("does-not-exist")
        let reader = FileUsageHistoryReader(directory: missing)
        let read = reader.read(span: .day, now: Date())
        XCTAssertEqual(read.folder, .missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    // 2. testSymlinkedFolderIsUnreadableAndTargetUntouched
    func testSymlinkedFolderIsUnreadableAndTargetUntouched() throws {
        let targetDir = tempDir.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let sampleDate = Date(timeIntervalSince1970: 1_790_000_000)
        let dayFile = targetDir.appendingPathComponent("samples-2026-09-21.jsonl")
        try writeSampleLine(try makeSample(t: sampleDate), to: dayFile)

        let symlinkDir = tempDir.appendingPathComponent("symlink")
        symlink(targetDir.path, symlinkDir.path)

        let initialAttrs = try FileManager.default.attributesOfItem(atPath: dayFile.path)
        let reader = FileUsageHistoryReader(directory: symlinkDir)
        let read = reader.read(span: .day, now: sampleDate)

        XCTAssertEqual(read.folder, .unreadable)
        XCTAssertTrue(read.samples.isEmpty)

        let currentAttrs = try FileManager.default.attributesOfItem(atPath: dayFile.path)
        XCTAssertEqual(initialAttrs[.modificationDate] as? Date, currentAttrs[.modificationDate] as? Date)
        XCTAssertEqual(initialAttrs[.size] as? UInt64, currentAttrs[.size] as? UInt64)
    }

    // 3. testFolderThatIsAFileIsUnreadable
    func testFolderThatIsAFileIsUnreadable() throws {
        let filePath = tempDir.appendingPathComponent("file-not-folder")
        try Data("hello".utf8).write(to: filePath)
        let reader = FileUsageHistoryReader(directory: filePath)
        let read = reader.read(span: .day, now: Date())
        XCTAssertEqual(read.folder, .unreadable)
    }

    // 4. testFolderSwappedAfterOpeningIsNotFollowed
    func testFolderSwappedAfterOpeningIsNotFollowed() throws {
        let origDir = tempDir.appendingPathComponent("orig")
        let otherDir = tempDir.appendingPathComponent("other")
        let movedDir = tempDir.appendingPathComponent("orig_moved")
        try FileManager.default.createDirectory(at: origDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)

        let sampleDate = Date(timeIntervalSince1970: 1_790_596_800) // 2026-09-28T12:00:00Z
        let sampleA = try makeSample(t: sampleDate, provider: .claude)
        let sampleB = try makeSample(t: sampleDate, provider: .codex)

        try writeSampleLine(sampleA, to: origDir.appendingPathComponent("samples-2026-09-28.jsonl"))
        try writeSampleLine(sampleB, to: otherDir.appendingPathComponent("samples-2026-09-28.jsonl"))

        let reader = FileUsageHistoryReader(directory: origDir, stageHook: { stage in
            if stage == .directoryOpened {
                rename(origDir.path, movedDir.path)
                symlink(otherDir.path, origDir.path)
            }
        })

        let read = reader.read(span: .day, now: sampleDate)
        XCTAssertEqual(read.folder, .present)
        XCTAssertEqual(read.samples.count, 1)
        XCTAssertEqual(read.samples.first?.provider, .claude)
    }

    // 5. testSymlinkedDayFileIsUnreadableAndNotFollowed
    func testSymlinkedDayFileIsUnreadableAndNotFollowed() throws {
        let dir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let outsideFile = tempDir.appendingPathComponent("outside.jsonl")
        let sampleDate = Date(timeIntervalSince1970: 1_790_596_800)
        try writeSampleLine(try makeSample(t: sampleDate), to: outsideFile)

        let linkPath = dir.appendingPathComponent("samples-2026-09-28.jsonl").path
        symlink(outsideFile.path, linkPath)

        let reader = FileUsageHistoryReader(directory: dir)
        let read = reader.read(span: .day, now: sampleDate)
        XCTAssertEqual(read.unreadableFiles, 1)
        XCTAssertTrue(read.samples.isEmpty)
    }

    // 6. testFIFOAtDayPathIsUnreadableAndReturnsPromptly
    func testFIFOAtDayPathIsUnreadableAndReturnsPromptly() {
        let dir = tempDir.appendingPathComponent("history")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fifoPath = dir.appendingPathComponent("samples-2026-09-28.jsonl").path
        mkfifo(fifoPath, 0o644)

        let sampleDate = Date(timeIntervalSince1970: 1_790_596_800)
        let reader = FileUsageHistoryReader(directory: dir)

        let start = Date()
        let read = reader.read(span: .day, now: sampleDate)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(elapsed, 1.0)
        XCTAssertEqual(read.unreadableFiles, 1)
        XCTAssertTrue(read.samples.isEmpty)
    }

    // 7. testDirectoryAtDayPathIsUnreadable
    func testDirectoryAtDayPathIsUnreadable() throws {
        let dir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let subDir = dir.appendingPathComponent("samples-2026-09-28.jsonl")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let sampleDate = Date(timeIntervalSince1970: 1_790_596_800)
        let reader = FileUsageHistoryReader(directory: dir)
        let read = reader.read(span: .day, now: sampleDate)

        XCTAssertEqual(read.unreadableFiles, 1)
        XCTAssertTrue(read.samples.isEmpty)
    }

    // 8. testOversizedDayFileIsUnreadable
    func testOversizedDayFileIsUnreadable() throws {
        let dir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dayFile = dir.appendingPathComponent("samples-2026-09-28.jsonl")

        let sampleDate = Date(timeIntervalSince1970: 1_790_596_800)
        for i in 0..<10 {
            try writeSampleLine(try makeSample(t: sampleDate.addingTimeInterval(Double(i))), to: dayFile)
        }
        let fileSize = try FileManager.default.attributesOfItem(atPath: dayFile.path)[.size] as? UInt64 ?? 0
        XCTAssertGreaterThan(fileSize, 1024)

        let reader = FileUsageHistoryReader(directory: dir, maxFileBytes: 1024)
        let read = reader.read(span: .day, now: sampleDate)

        XCTAssertEqual(read.unreadableFiles, 1)
        XCTAssertTrue(read.samples.isEmpty)
    }

    // 9. testFileTruncatedAfterStatIsUnreadable
    func testFileTruncatedAfterStatIsUnreadable() throws {
        let dir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dayFile = dir.appendingPathComponent("samples-2026-09-28.jsonl")

        let sampleDate = Date(timeIntervalSince1970: 1_790_596_800)
        try writeSampleLine(try makeSample(t: sampleDate), to: dayFile)
        try writeSampleLine(try makeSample(t: sampleDate.addingTimeInterval(10)), to: dayFile)

        let reader = FileUsageHistoryReader(directory: dir, stageHook: { stage in
            if case .fileStatted = stage {
                truncate(dayFile.path, 50)
            }
        })

        let read = reader.read(span: .day, now: sampleDate)
        XCTAssertEqual(read.unreadableFiles, 1)
        XCTAssertTrue(read.samples.isEmpty)
    }

    // 10. testFilePrunedAfterListingIsSkippedNotCounted
    func testFilePrunedAfterListingIsSkippedNotCounted() throws {
        let dir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let now = Date(timeIntervalSince1970: 1_790_596_800) // 2026-09-28T12:00:00Z
        let yesterday = now.addingTimeInterval(-86400) // 2026-09-27T12:00:00Z

        let fileYesterday = dir.appendingPathComponent("samples-2026-09-27.jsonl")
        let fileToday = dir.appendingPathComponent("samples-2026-09-28.jsonl")

        try writeSampleLine(try makeSample(t: yesterday), to: fileYesterday)
        try writeSampleLine(try makeSample(t: now), to: fileToday)

        let reader = FileUsageHistoryReader(directory: dir, stageHook: { stage in
            if stage == .listed {
                unlink(fileYesterday.path)
            }
        })

        let read = reader.read(span: .day, now: now)
        XCTAssertEqual(read.unreadableFiles, 0)
        XCTAssertEqual(read.samples.count, 1)
        XCTAssertEqual(read.samples.first?.t, now)
    }

    // 11. testMalformedLineIsSkippedAndCountedOthersKept
    func testMalformedLineIsSkippedAndCountedOthersKept() throws {
        let dir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dayFile = dir.appendingPathComponent("samples-2026-09-28.jsonl")

        let now = Date(timeIntervalSince1970: 1_790_596_800)
        let s1 = try makeSample(t: now.addingTimeInterval(-100))
        let s2 = try makeSample(t: now)

        try writeSampleLine(s1, to: dayFile)
        let broken = Data("{\"broken\"\n".utf8)
        let handle = try FileHandle(forWritingTo: dayFile)
        try handle.seekToEnd()
        try handle.write(contentsOf: broken)
        try handle.close()
        try writeSampleLine(s2, to: dayFile)

        let reader = FileUsageHistoryReader(directory: dir)
        let read = reader.read(span: .day, now: now)

        XCTAssertEqual(read.samples.count, 2)
        XCTAssertEqual(read.skippedLines, 1)
    }

    // 12. testUnterminatedFragmentInTodaysFileIsIgnoredNotCounted
    func testUnterminatedFragmentInTodaysFileIsIgnoredNotCounted() throws {
        let dir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dayFile = dir.appendingPathComponent("samples-2026-09-28.jsonl")

        let now = Date(timeIntervalSince1970: 1_790_596_800)
        let s1 = try makeSample(t: now.addingTimeInterval(-100))
        let s2 = try makeSample(t: now)

        try writeSampleLine(s1, to: dayFile)
        try writeSampleLine(s2, to: dayFile)

        let frag = Data("{\"outcome\":\"live\",\"provider\":\"claude\"".utf8) // no newline
        let handle = try FileHandle(forWritingTo: dayFile)
        try handle.seekToEnd()
        try handle.write(contentsOf: frag)
        try handle.close()

        let reader = FileUsageHistoryReader(directory: dir)
        let read = reader.read(span: .day, now: now)

        XCTAssertEqual(read.samples.count, 2)
        XCTAssertEqual(read.skippedLines, 0)
    }

    // 13. testUnterminatedFragmentInAnOlderFileIsCounted
    func testUnterminatedFragmentInAnOlderFileIsCounted() throws {
        let dir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let now = Date(timeIntervalSince1970: 1_790_596_800) // 2026-09-28
        let yesterday = now.addingTimeInterval(-86400) // 2026-09-27
        let dayFile = dir.appendingPathComponent("samples-2026-09-27.jsonl")

        let s1 = try makeSample(t: yesterday.addingTimeInterval(-100))
        let s2 = try makeSample(t: yesterday)

        try writeSampleLine(s1, to: dayFile)
        try writeSampleLine(s2, to: dayFile)

        let frag = Data("{\"outcome\":\"live\",\"provider\":\"claude\"".utf8) // no newline
        let handle = try FileHandle(forWritingTo: dayFile)
        try handle.seekToEnd()
        try handle.write(contentsOf: frag)
        try handle.close()

        let reader = FileUsageHistoryReader(directory: dir)
        let read = reader.read(span: .week, now: now)

        XCTAssertEqual(read.samples.count, 2)
        XCTAssertEqual(read.skippedLines, 1)
    }

    // 14. testInvalidRecordsAreSkipped
    func testInvalidRecordsAreSkipped() throws {
        let dir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dayFile = dir.appendingPathComponent("samples-2026-09-28.jsonl")

        let lineV2 = "{\"outcome\":\"unavailable:transport\",\"provider\":\"claude\",\"t\":\"2026-09-28T12:00:00.000Z\",\"v\":2}\n"
        let lineLiveNoSnap = "{\"outcome\":\"live\",\"provider\":\"claude\",\"t\":\"2026-09-28T12:00:00.000Z\",\"v\":1}\n"
        let lineSnapMismatch = "{\"outcome\":\"unavailable:transport\",\"provider\":\"claude\",\"snapshot\":{\"pools\":[],\"provider\":\"codex\",\"readAt\":\"2026-09-28T12:00:00.000Z\",\"source\":\"codex.test\",\"sourceDisplayName\":\"Test\",\"windows\":[]},\"t\":\"2026-09-28T12:00:00.000Z\",\"v\":1}\n"

        let content = lineV2 + lineLiveNoSnap + lineSnapMismatch
        try Data(content.utf8).write(to: dayFile)

        let now = Date(timeIntervalSince1970: 1_790_596_800)
        let reader = FileUsageHistoryReader(directory: dir)
        let read = reader.read(span: .day, now: now)

        XCTAssertTrue(read.samples.isEmpty)
        XCTAssertEqual(read.skippedLines, 3)
    }

    // 15. testOnlySpanDaysAreOpened
    func testOnlySpanDaysAreOpened() throws {
        let dir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // now = 2026-09-28T00:30:00Z. Span .day duration is 86,400s -> start is 2026-09-27T00:30:00Z.
        // UTC days in span: 2026-09-27 and 2026-09-28.
        // Day 2026-09-26 is outside span days!
        let now = ISO8601DateFormatter().date(from: "2026-09-28T00:30:00Z")!
        let inSpanTime = ISO8601DateFormatter().date(from: "2026-09-27T12:00:00Z")!

        let sampleWrongFile = try makeSample(t: inSpanTime)
        let file26 = dir.appendingPathComponent("samples-2026-09-26.jsonl")
        try writeSampleLine(sampleWrongFile, to: file26)

        let file28 = dir.appendingPathComponent("samples-2026-09-28.jsonl")
        try writeSampleLine(try makeSample(t: now), to: file28)

        let reader = FileUsageHistoryReader(directory: dir)
        let read = reader.read(span: .day, now: now)

        XCTAssertEqual(read.samples.count, 1)
        XCTAssertEqual(read.samples.first?.t, now)
    }

    // 16. testSamplesOutsideSpanAreDropped
    func testSamplesOutsideSpanAreDropped() throws {
        let dir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let now = ISO8601DateFormatter().date(from: "2026-09-28T12:00:00Z")!
        // span .day: start is 2026-09-27T12:00:00Z

        let file27 = dir.appendingPathComponent("samples-2026-09-27.jsonl")
        let sBeforeStart = try makeSample(t: ISO8601DateFormatter().date(from: "2026-09-27T10:00:00Z")!)
        let sInSpan1 = try makeSample(t: ISO8601DateFormatter().date(from: "2026-09-27T14:00:00Z")!)
        try writeSampleLine(sBeforeStart, to: file27)
        try writeSampleLine(sInSpan1, to: file27)

        let file28 = dir.appendingPathComponent("samples-2026-09-28.jsonl")
        let sInSpan2 = try makeSample(t: ISO8601DateFormatter().date(from: "2026-09-28T11:00:00Z")!)
        let sAfterNow = try makeSample(t: ISO8601DateFormatter().date(from: "2026-09-28T13:00:00Z")!)
        try writeSampleLine(sInSpan2, to: file28)
        try writeSampleLine(sAfterNow, to: file28)

        let reader = FileUsageHistoryReader(directory: dir)
        let read = reader.read(span: .day, now: now)

        XCTAssertEqual(read.samples.count, 2)
        XCTAssertEqual(read.samples.map(\.t), [sInSpan1.t, sInSpan2.t])
    }

    // 17. testRecordingStartedAtOnlyWhenOldestFileIsInSpan
    func testRecordingStartedAtOnlyWhenOldestFileIsInSpan() throws {
        let dir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let now = ISO8601DateFormatter().date(from: "2026-09-28T12:00:00Z")!
        let t27 = ISO8601DateFormatter().date(from: "2026-09-27T08:00:00Z")!
        let file27 = dir.appendingPathComponent("samples-2026-09-27.jsonl")
        try writeSampleLine(try makeSample(t: t27), to: file27)

        let file28 = dir.appendingPathComponent("samples-2026-09-28.jsonl")
        try writeSampleLine(try makeSample(t: now), to: file28)

        let reader = FileUsageHistoryReader(directory: dir)

        // Case A: span .week covers 27 Sep. Oldest file is 27 Sep -> recordingStartedAt == t27
        let readWeek = reader.read(span: .week, now: now)
        XCTAssertEqual(readWeek.recordingStartedAt, t27)

        // Case B: Add older file outside week span
        let tOlder = ISO8601DateFormatter().date(from: "2026-09-10T12:00:00Z")!
        let fileOlder = dir.appendingPathComponent("samples-2026-09-10.jsonl")
        try writeSampleLine(try makeSample(t: tOlder), to: fileOlder)

        let readWeekWithOlder = reader.read(span: .week, now: now)
        XCTAssertNil(readWeekWithOlder.recordingStartedAt)
    }

    // 18. testHasRecordingEvidence
    func testHasRecordingEvidence() throws {
        let now = ISO8601DateFormatter().date(from: "2026-09-28T12:00:00Z")!

        // 1. Only today's zero-byte file -> false
        let dir1 = tempDir.appendingPathComponent("h1")
        try FileManager.default.createDirectory(at: dir1, withIntermediateDirectories: true)
        try Data().write(to: dir1.appendingPathComponent("samples-2026-09-28.jsonl"))
        XCTAssertFalse(FileUsageHistoryReader(directory: dir1).read(span: .day, now: now).hasRecording)

        // 2. Only today's file holding a single fragment -> false
        let dir2 = tempDir.appendingPathComponent("h2")
        try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
        try Data("{\"frag\"".utf8).write(to: dir2.appendingPathComponent("samples-2026-09-28.jsonl"))
        XCTAssertFalse(FileUsageHistoryReader(directory: dir2).read(span: .day, now: now).hasRecording)

        // 3. A span file whose only sample is before start -> true
        let dir3 = tempDir.appendingPathComponent("h3")
        try FileManager.default.createDirectory(at: dir3, withIntermediateDirectories: true)
        let sBefore = try makeSample(t: ISO8601DateFormatter().date(from: "2026-09-27T10:00:00Z")!)
        try writeSampleLine(sBefore, to: dir3.appendingPathComponent("samples-2026-09-27.jsonl"))
        let read3 = FileUsageHistoryReader(directory: dir3).read(span: .day, now: now)
        XCTAssertTrue(read3.samples.isEmpty)
        XCTAssertTrue(read3.hasRecording)

        // 4. A non-empty file outside the span's days -> true
        let dir4 = tempDir.appendingPathComponent("h4")
        try FileManager.default.createDirectory(at: dir4, withIntermediateDirectories: true)
        try writeSampleLine(try makeSample(t: ISO8601DateFormatter().date(from: "2026-09-01T12:00:00Z")!), to: dir4.appendingPathComponent("samples-2026-09-01.jsonl"))
        XCTAssertTrue(FileUsageHistoryReader(directory: dir4).read(span: .day, now: now).hasRecording)

        // 5. A zero-byte file outside the span's days -> false
        let dir5 = tempDir.appendingPathComponent("h5")
        try FileManager.default.createDirectory(at: dir5, withIntermediateDirectories: true)
        try Data().write(to: dir5.appendingPathComponent("samples-2026-09-01.jsonl"))
        XCTAssertFalse(FileUsageHistoryReader(directory: dir5).read(span: .day, now: now).hasRecording)
    }

    // 19. testGoldenFixtureReadsBack
    func testGoldenFixtureReadsBack() throws {
        let dir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let fixtureURL = URL(fileURLWithPath: #file)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/usage-samples-v1.jsonl")

        let fixtureData = try Data(contentsOf: fixtureURL)
        let dayFile = dir.appendingPathComponent("samples-2026-09-23.jsonl")
        try fixtureData.write(to: dayFile)

        let decoder = CacheCoding.decoder()
        var expectedSamples: [UsageSample] = []
        let lines = fixtureData.split(separator: 0x0A)
        for line in lines {
            expectedSamples.append(try decoder.decode(UsageSample.self, from: line))
        }
        XCTAssertEqual(expectedSamples.count, 4)

        let now = ISO8601DateFormatter().date(from: "2026-09-23T23:59:59Z")!
        let reader = FileUsageHistoryReader(directory: dir)
        let read = reader.read(span: .day, now: now)

        XCTAssertEqual(read.samples, expectedSamples)
    }

    // 20. testUnreadableFilePlusReadableFileGivesLoadedWithNote
    func testUnreadableFilePlusReadableFileGivesLoadedWithNote() throws {
        let dir = tempDir.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let now = ISO8601DateFormatter().date(from: "2026-09-28T12:00:00Z")!
        // 27 Sep file is a directory -> unreadable
        let badFile = dir.appendingPathComponent("samples-2026-09-27.jsonl")
        try FileManager.default.createDirectory(at: badFile, withIntermediateDirectories: true)

        // 28 Sep file is valid
        let goodFile = dir.appendingPathComponent("samples-2026-09-28.jsonl")
        try writeSampleLine(try makeSample(t: now), to: goodFile)

        let reader = FileUsageHistoryReader(directory: dir)
        let read = reader.read(span: .day, now: now)

        XCTAssertEqual(read.unreadableFiles, 1)
        XCTAssertEqual(read.samples.count, 1)

        let input = HistoryProviderInput(provider: .claude, corePool: try QuotaPool(validating: "claude.pool"), pollInterval: 300)
        let state = UsageHistoryBuilder.state(read: read, span: .day, now: now, registered: [input], known: [input])

        guard case .loaded(let history) = state else {
            XCTFail("Expected .loaded")
            return
        }
        XCTAssertTrue(history.someHistoryUnreadable)
    }
}
