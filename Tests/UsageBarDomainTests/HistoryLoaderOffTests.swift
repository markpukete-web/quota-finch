import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

/// v1.3 Settings slice 2, Task 4: the History loader reads the switch log beside the samples.
@MainActor
final class HistoryLoaderOffTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HistoryLoaderOffTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func at(_ hoursAgo: Double) -> Date { now.addingTimeInterval(-hoursAgo * 3600) }

    private func inputs(off: Set<ProviderID> = []) throws -> HistoryInputs {
        let input = HistoryProviderInput(provider: .codex, corePool: try QuotaPool(validating: "codex.subscription"),
                                         pollInterval: 300)
        return HistoryInputs(registered: [input], known: [input], off: off)
    }

    private func record(_ hoursAgo: Double, on: Bool, seq: Int) -> ProviderSwitchRecord {
        ProviderSwitchRecord(t: at(hoursAgo), provider: .codex, on: on, seq: seq)
    }

    private func offs(_ read: ProviderSwitchRead?, off: Set<ProviderID> = []) throws -> SwitchEvidence {
        HistoryLoader.offStretches(read, inputs: try inputs(off: off), span: .day, now: now)
    }

    func testLoaderPassesOffStretches() throws {
        let evidence = try offs(ProviderSwitchRead(records: [record(3, on: false, seq: 1),
                                                             record(2, on: true, seq: 2)],
                                                   skippedLines: 0, unreadable: false))
        XCTAssertEqual(evidence.stretches[.codex], [ProviderOffStretch(from: at(3), until: at(2))])
        XCTAssertFalse(evidence.readFailed)
        XCTAssertFalse(evidence.notRecorded)
    }

    func testUnreadableSwitchLogFlagsHistory() throws {
        // Off in the setting with no records would be a lost Off (rule 8). The read failure explains it.
        let evidence = try offs(ProviderSwitchRead(records: [], skippedLines: 0, unreadable: true), off: [.codex])
        XCTAssertTrue(evidence.stretches.isEmpty)
        XCTAssertTrue(evidence.readFailed)
        XCTAssertFalse(evidence.notRecorded)
    }

    func testSkippedSwitchLinesFlagHistory() throws {
        let evidence = try offs(ProviderSwitchRead(records: [record(3, on: false, seq: 1),
                                                             record(2, on: true, seq: 2)],
                                                   skippedLines: 1, unreadable: false))
        XCTAssertEqual(evidence.stretches[.codex]?.count, 1)
        XCTAssertTrue(evidence.readFailed)
        XCTAssertFalse(evidence.notRecorded)
    }

    func testBadLineGapIsAReadFailureOnly() throws {
        // The bad line was seq 2: a seq hole makes the fold incomplete, and the bad line is the certain cause.
        let evidence = try offs(ProviderSwitchRead(records: [record(3, on: false, seq: 1),
                                                             record(2, on: true, seq: 3)],
                                                   skippedLines: 1, unreadable: false))
        XCTAssertTrue(evidence.readFailed)
        XCTAssertFalse(evidence.notRecorded)
    }

    func testIncompleteLogFlagsHistory() throws {
        // The log ends off, but the current setting is on: the On record was lost.
        let evidence = try offs(ProviderSwitchRead(records: [record(3, on: false, seq: 1)],
                                                   skippedLines: 0, unreadable: false))
        XCTAssertTrue(evidence.stretches.isEmpty)
        XCTAssertFalse(evidence.readFailed)
        XCTAssertTrue(evidence.notRecorded)
    }

    func testNoSwitchReaderMeansNoStretchesAndNoFlag() throws {
        let evidence = try offs(nil, off: [.codex])
        XCTAssertTrue(evidence.stretches.isEmpty)
        XCTAssertFalse(evidence.readFailed)
        XCTAssertFalse(evidence.notRecorded)
    }

    func testSwitchOnlyHistoryLoadsWithRealReaders() async throws {
        let switches = FileProviderSwitchLog(directory: root.appendingPathComponent("support"))
        try switches.append(record(3, on: false, seq: 1))
        let emptyFolder = root.appendingPathComponent("history-empty", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyFolder, withIntermediateDirectories: true)

        for folder in [root.appendingPathComponent("history-missing"), emptyFolder] {
            let loader = HistoryLoader(reader: FileUsageHistoryReader(directory: folder), clock: TestWallClock(now),
                                       inputs: try inputs(off: [.codex]), switchReader: switches)
            loader.activate()
            let deadline = Date().addingTimeInterval(3)
            while case .loading = loader.state, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
            guard case let .loaded(history) = loader.state else {
                return XCTFail("\(folder.lastPathComponent): expected .loaded, got \(loader.state)")
            }
            XCTAssertEqual(history.providers.first?.offStretches, [ProviderOffStretch(from: at(3), until: nil)],
                           folder.lastPathComponent)
            XCTAssertFalse(history.someHistoryUnreadable, folder.lastPathComponent)
        }
    }
}
