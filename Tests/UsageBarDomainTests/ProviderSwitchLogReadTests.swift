import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

/// v1.3 Settings slice 2, Task 2: reading `provider-switches.jsonl` with the sample reader's protections. The
/// symlink rows point at valid targets, so removing `O_NOFOLLOW` changes the result instead of another guard
/// catching it (Codex S07 on plan v1, 6 Nov 2026).
final class ProviderSwitchLogReadTests: XCTestCase {
    private var root: URL!
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProviderSwitchLogReadTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let root {
            chmod(root.appendingPathComponent("locked").path, 0o700)
            try? FileManager.default.removeItem(at: root)
        }
        super.tearDown()
    }

    private func at(_ hours: Double) -> Date { t0.addingTimeInterval(hours * 3600) }

    private func line(_ hours: Double, on: Bool, seq: Int?) throws -> String {
        let encoder = CacheCoding.encoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(ProviderSwitchRecord(t: at(hours), provider: .codex, on: on, seq: seq))
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    /// A directory under `root` holding the log file with exactly `contents`.
    private func folder(_ name: String, contents: String) throws -> URL {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: dir.appendingPathComponent(FileProviderSwitchLog.fileName))
        return dir
    }

    private func read(_ dir: URL) -> ProviderSwitchRead { FileProviderSwitchLog(directory: dir).readSwitches() }

    func testDirectoryMissingIsEmptyAndClean() {
        XCTAssertEqual(read(root.appendingPathComponent("absent")),
                       ProviderSwitchRead(records: [], skippedLines: 0, unreadable: false))
    }

    func testFileMissingIsEmptyAndClean() throws {
        let dir = root.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        XCTAssertEqual(read(dir), ProviderSwitchRead(records: [], skippedLines: 0, unreadable: false))
    }

    func testValidLinesDecodeInFileOrder() throws {
        let dir = try folder("valid", contents: try line(5, on: false, seq: 1) + line(2, on: true, seq: 2))
        let result = read(dir)
        XCTAssertEqual(result.records.map(\.t), [at(5), at(2)])
        XCTAssertEqual(result.records.map(\.seq), [1, 2])
        XCTAssertEqual(result.skippedLines, 0)
        XCTAssertFalse(result.unreadable)
    }

    func testBadLineIsSkippedBesideValidOne() throws {
        let dir = try folder("bad", contents: try line(1, on: false, seq: 1) + "not json\n")
        let result = read(dir)
        XCTAssertEqual(result.records.map(\.seq), [1])
        XCTAssertEqual(result.skippedLines, 1)
        XCTAssertFalse(result.unreadable)
    }

    func testUnterminatedFinalFragmentIsSkipped() throws {
        let dir = try folder("fragment", contents: try line(1, on: false, seq: 1) + #"{"on":true,"prov"#)
        let result = read(dir)
        XCTAssertEqual(result.records.map(\.seq), [1])
        XCTAssertEqual(result.skippedLines, 1)
        XCTAssertFalse(result.unreadable)
    }

    func testDirectorySymlinkToValidDirectoryIsUnreadable() throws {
        let real = try folder("real", contents: try line(1, on: false, seq: 1))
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        XCTAssertEqual(read(real).records.count, 1, "the target itself must read, so only O_NOFOLLOW rejects the link")
        XCTAssertEqual(read(link), ProviderSwitchRead(records: [], skippedLines: 0, unreadable: true))
    }

    func testFileSymlinkToValidFileIsUnreadable() throws {
        let real = try folder("target", contents: try line(1, on: false, seq: 1))
        let dir = root.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: dir.appendingPathComponent(FileProviderSwitchLog.fileName),
            withDestinationURL: real.appendingPathComponent(FileProviderSwitchLog.fileName)
        )
        XCTAssertEqual(read(dir), ProviderSwitchRead(records: [], skippedLines: 0, unreadable: true))
    }

    func testNotARegularFileIsUnreadable() throws {
        let dir = root.appendingPathComponent("dirfile", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(FileProviderSwitchLog.fileName),
                                                withIntermediateDirectories: true)
        XCTAssertEqual(read(dir), ProviderSwitchRead(records: [], skippedLines: 0, unreadable: true))
    }

    func testOverCapIsUnreadable() throws {
        var contents = try line(1, on: false, seq: 1)
        contents += String(repeating: "x", count: FileProviderSwitchLog.maxFileBytes + 1 - contents.utf8.count) + "\n"
        let dir = try folder("big", contents: contents)
        XCTAssertEqual(read(dir), ProviderSwitchRead(records: [], skippedLines: 0, unreadable: true))
    }

    func testOtherOpenErrorIsUnreadable() throws {
        let dir = try folder("locked", contents: try line(1, on: false, seq: 1))
        XCTAssertEqual(chmod(dir.path, 0o000), 0)
        XCTAssertEqual(read(dir), ProviderSwitchRead(records: [], skippedLines: 0, unreadable: true))
    }

    func testRoundTripWithAppend() throws {
        let dir = root.appendingPathComponent("roundtrip", isDirectory: true)
        let log = FileProviderSwitchLog(directory: dir)
        let written = [ProviderSwitchRecord(t: at(1), provider: .codex, on: false, seq: 1),
                       ProviderSwitchRecord(t: at(2), provider: .claude, on: false, seq: 1),
                       ProviderSwitchRecord(t: at(3), provider: .codex, on: true, seq: 2)]
        for record in written { try log.append(record) }
        XCTAssertEqual(log.readSwitches(), ProviderSwitchRead(records: written, skippedLines: 0, unreadable: false))
    }

    /// Codex's third sequence (plan review F1): a bad line where On(2) was. The seq hole drops the bridged stretch.
    func testBadLineBetweenRecordsIsAGap() throws {
        let dir = try folder("gap", contents: try line(1, on: false, seq: 1) + "garbage\n"
                                + line(3, on: false, seq: 3) + line(4, on: true, seq: 4))
        let result = read(dir)
        XCTAssertEqual(result.skippedLines, 1)
        let stretches = ProviderSwitchHistory.offStretches(records: result.records, provider: .codex, currentlyOff: false,
                                                           expectedSeq: nil, start: t0, end: at(10))
        XCTAssertEqual(stretches, ProviderOffStretches(stretches: [ProviderOffStretch(from: at(3), until: at(4))],
                                                       incomplete: true))
    }
}
