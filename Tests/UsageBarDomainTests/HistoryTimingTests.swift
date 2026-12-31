import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime
@testable import UsageBarProviders

final class HistoryTimingTests: XCTestCase {
    func testThirtyDaysOfSamplesDecodeWithinBudget() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QF_TIMING"] == "1", "Requires QF_TIMING=1")

        // Build 31 days of sample lines in memory with CacheCoding.encoder() (outputFormatting = [.sortedKeys])
        // 144 reads a day per provider for 3 providers = 31 * 144 * 3 = 13,392 lines.
        // Real shapes from Tests/Fixtures/usage-samples-v1.jsonl:
        // Claude: 3 windows
        // Codex: 1 window
        // Antigravity: 4 windows
        let encoder = CacheCoding.encoder()
        encoder.outputFormatting = [.sortedKeys]

        let poolClaude = QuotaPoolInfo(pool: try QuotaPool(validating: "claude.subscription"), displayName: "Claude subscription")
        let poolCodex = QuotaPoolInfo(pool: try QuotaPool(validating: "codex.subscription"), displayName: "Codex subscription")
        let poolGemini = QuotaPoolInfo(pool: try QuotaPool(validating: "gemini"), displayName: "Gemini Models")
        let pool3p = QuotaPoolInfo(pool: try QuotaPool(validating: "3p"), displayName: "Claude and GPT models")

        let winClaude1 = UsageWindow(id: try WindowID(validating: "claude.five-hour"), pool: poolClaude.pool, period: .session, displayLabel: "5h", used: try Percentage(used: 24.5), resetsAt: Date(timeIntervalSince1970: 1787363999), semantics: .fixedBoundary)
        let winClaude2 = UsageWindow(id: try WindowID(validating: "claude.seven-day"), pool: poolClaude.pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 50.0), resetsAt: Date(timeIntervalSince1970: 1787875200), semantics: .fixedBoundary)
        let winClaude3 = UsageWindow(id: try WindowID(validating: "claude.extra"), pool: poolClaude.pool, period: .session, displayLabel: "extra", used: try Percentage(used: 10.0), resetsAt: Date(timeIntervalSince1970: 1787363999), semantics: .fixedBoundary)

        let winCodex1 = UsageWindow(id: try WindowID(validating: "codex.primary"), pool: poolCodex.pool, period: .session, displayLabel: "5h", used: try Percentage(used: 74.0), resetsAt: Date(timeIntervalSince1970: 1787762376), semantics: .fixedBoundary)

        let winAG1 = UsageWindow(id: try WindowID(validating: "antigravity.gemini-weekly"), pool: poolGemini.pool, period: .weekly, displayLabel: "wk", used: try Percentage(used: 4.0), resetsAt: Date(timeIntervalSince1970: 1787618542), semantics: .fixedBoundary)
        let winAG2 = UsageWindow(id: try WindowID(validating: "antigravity.gemini-5h"), pool: poolGemini.pool, period: .session, displayLabel: "5h", used: try Percentage(used: 2.0), resetsAt: Date(timeIntervalSince1970: 1787290160), semantics: .fixedBoundary)
        let winAG3 = UsageWindow(id: try WindowID(validating: "antigravity.3p-weekly"), pool: pool3p.pool, period: .weekly, displayLabel: "wk", used: try Percentage(used: 0.0), resetsAt: Date(timeIntervalSince1970: 1787877364), semantics: .idleRolling)
        let winAG4 = UsageWindow(id: try WindowID(validating: "antigravity.3p-5h"), pool: pool3p.pool, period: .session, displayLabel: "5h", used: try Percentage(used: 0.0), resetsAt: Date(timeIntervalSince1970: 1787290564), semantics: .idleRolling)

        let baseDate = Date(timeIntervalSince1970: 1758632400) // 2025-09-23 13:00:00 UTC
        var encodedLines: [Data] = []
        encodedLines.reserveCapacity(31 * 144 * 3)

        for day in 0..<31 {
            for readIndex in 0..<144 {
                let t = baseDate.addingTimeInterval(Double(day * 86400 + readIndex * 300))

                // Claude (3 windows)
                let snapClaude = ProviderSnapshot(
                    provider: .claude,
                    reading: ProviderReading(windows: [winClaude1, winClaude2, winClaude3], pools: [poolClaude]),
                    source: try SourceID(validating: "claude.oauth.usage"),
                    sourceDisplayName: "Claude CLI",
                    readAt: t
                )
                let sampleClaude = UsageSample(v: 1, t: t, provider: .claude, outcome: "live", snapshot: snapClaude)
                encodedLines.append(try encoder.encode(sampleClaude))

                // Codex (1 window)
                let snapCodex = ProviderSnapshot(
                    provider: .codex,
                    reading: ProviderReading(windows: [winCodex1], pools: [poolCodex]),
                    source: try SourceID(validating: "codex.oauth.usage"),
                    sourceDisplayName: "Codex OAuth",
                    readAt: t
                )
                let sampleCodex = UsageSample(v: 1, t: t, provider: .codex, outcome: "live", snapshot: snapCodex)
                encodedLines.append(try encoder.encode(sampleCodex))

                // Antigravity (4 windows)
                let snapAG = ProviderSnapshot(
                    provider: .antigravity,
                    reading: ProviderReading(windows: [winAG1, winAG2, winAG3, winAG4], pools: [poolGemini, pool3p]),
                    source: try SourceID(validating: "antigravity.local.probe"),
                    sourceDisplayName: "Antigravity Loopback",
                    readAt: t
                )
                let sampleAG = UsageSample(v: 1, t: t, provider: .antigravity, outcome: "live", snapshot: snapAG)
                encodedLines.append(try encoder.encode(sampleAG))
            }
        }

        XCTAssertEqual(encodedLines.count, 13392)

        let decoder = CacheCoding.decoder()
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for data in encodedLines {
                _ = try! decoder.decode(UsageSample.self, from: data)
            }
        }

        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        print("decoded \(encodedLines.count) lines in \(String(format: "%.3f", seconds)) s")
        XCTAssertLessThan(seconds, 0.5, "Decoding took too long: \(seconds) s (budget: 0.5 s)")
    }

    func testThirtyDaySpanReadsAndBuildsWithinBudget() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QF_TIMING"] == "1", "Requires QF_TIMING=1")

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("timing-30d-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let sampleLog = FileUsageSampleLog(directory: tempDir)

        let poolClaude = QuotaPoolInfo(pool: try QuotaPool(validating: "claude.subscription"), displayName: "Claude subscription")
        let poolCodex = QuotaPoolInfo(pool: try QuotaPool(validating: "codex.subscription"), displayName: "Codex subscription")
        let poolGemini = QuotaPoolInfo(pool: try QuotaPool(validating: "gemini"), displayName: "Gemini Models")
        let pool3p = QuotaPoolInfo(pool: try QuotaPool(validating: "3p"), displayName: "Claude and GPT models")

        let winClaude1 = UsageWindow(id: try WindowID(validating: "claude.five-hour"), pool: poolClaude.pool, period: .session, displayLabel: "5h", used: try Percentage(used: 24.5), resetsAt: Date(timeIntervalSince1970: 1787363999), semantics: .fixedBoundary)
        let winClaude2 = UsageWindow(id: try WindowID(validating: "claude.seven-day"), pool: poolClaude.pool, period: .weekly, displayLabel: "7d", used: try Percentage(used: 50.0), resetsAt: Date(timeIntervalSince1970: 1787875200), semantics: .fixedBoundary)
        let winClaude3 = UsageWindow(id: try WindowID(validating: "claude.extra"), pool: poolClaude.pool, period: .session, displayLabel: "extra", used: try Percentage(used: 10.0), resetsAt: Date(timeIntervalSince1970: 1787363999), semantics: .fixedBoundary)

        let winCodex1 = UsageWindow(id: try WindowID(validating: "codex.primary"), pool: poolCodex.pool, period: .session, displayLabel: "5h", used: try Percentage(used: 74.0), resetsAt: Date(timeIntervalSince1970: 1787762376), semantics: .fixedBoundary)

        let winAG1 = UsageWindow(id: try WindowID(validating: "antigravity.gemini-weekly"), pool: poolGemini.pool, period: .weekly, displayLabel: "wk", used: try Percentage(used: 4.0), resetsAt: Date(timeIntervalSince1970: 1787618542), semantics: .fixedBoundary)
        let winAG2 = UsageWindow(id: try WindowID(validating: "antigravity.gemini-5h"), pool: poolGemini.pool, period: .session, displayLabel: "5h", used: try Percentage(used: 2.0), resetsAt: Date(timeIntervalSince1970: 1787290160), semantics: .fixedBoundary)
        let winAG3 = UsageWindow(id: try WindowID(validating: "antigravity.3p-weekly"), pool: pool3p.pool, period: .weekly, displayLabel: "wk", used: try Percentage(used: 0.0), resetsAt: Date(timeIntervalSince1970: 1787877364), semantics: .idleRolling)
        let winAG4 = UsageWindow(id: try WindowID(validating: "antigravity.3p-5h"), pool: pool3p.pool, period: .session, displayLabel: "5h", used: try Percentage(used: 0.0), resetsAt: Date(timeIntervalSince1970: 1787290564), semantics: .idleRolling)

        let baseDate = Date(timeIntervalSince1970: 1758632400) // 2025-09-23 13:00:00 UTC
        var totalWritten = 0

        for day in 0..<31 {
            for readIndex in 0..<144 {
                let t = baseDate.addingTimeInterval(Double(day * 86400 + readIndex * 300))

                // Claude
                let snapClaude = ProviderSnapshot(
                    provider: .claude,
                    reading: ProviderReading(windows: [winClaude1, winClaude2, winClaude3], pools: [poolClaude]),
                    source: try SourceID(validating: "claude.oauth.usage"),
                    sourceDisplayName: "Claude CLI",
                    readAt: t
                )
                try sampleLog.append(UsageSample(v: 1, t: t, provider: .claude, outcome: "live", snapshot: snapClaude))

                // Codex
                let snapCodex = ProviderSnapshot(
                    provider: .codex,
                    reading: ProviderReading(windows: [winCodex1], pools: [poolCodex]),
                    source: try SourceID(validating: "codex.oauth.usage"),
                    sourceDisplayName: "Codex OAuth",
                    readAt: t
                )
                try sampleLog.append(UsageSample(v: 1, t: t, provider: .codex, outcome: "live", snapshot: snapCodex))

                // Antigravity
                let snapAG = ProviderSnapshot(
                    provider: .antigravity,
                    reading: ProviderReading(windows: [winAG1, winAG2, winAG3, winAG4], pools: [poolGemini, pool3p]),
                    source: try SourceID(validating: "antigravity.local.probe"),
                    sourceDisplayName: "Antigravity Loopback",
                    readAt: t
                )
                try sampleLog.append(UsageSample(v: 1, t: t, provider: .antigravity, outcome: "live", snapshot: snapAG))

                totalWritten += 3
            }
        }

        XCTAssertEqual(totalWritten, 13392)

        let reader = FileUsageHistoryReader(directory: tempDir)
        let now = baseDate.addingTimeInterval(Double(31 * 86400))
        let expectedFirst = baseDate.addingTimeInterval(86_400)
        let expectedLast = baseDate.addingTimeInterval(Double(30 * 86_400 + 143 * 300))
        let registered: [HistoryProviderInput] = [
            HistoryProviderInput(provider: .claude, corePool: poolClaude.pool, pollInterval: 300),
            HistoryProviderInput(provider: .codex, corePool: poolCodex.pool, pollInterval: 300),
            HistoryProviderInput(provider: .antigravity, corePool: poolGemini.pool, pollInterval: 300)
        ]
        let known: [HistoryProviderInput] = KnownProviders.descriptors.map { desc in
            HistoryProviderInput(provider: desc.provider, corePool: desc.presentation.corePool, pollInterval: desc.pollInterval)
        }

        let clock = ContinuousClock()
        var historyState: HistoryState? = nil
        var readResult: UsageHistoryRead? = nil
        let elapsed = clock.measure {
            let res = reader.read(span: .month, now: now)
            readResult = res
            historyState = UsageHistoryBuilder.state(
                read: res,
                span: .month,
                now: now,
                registered: registered,
                known: known
            )
        }

        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let read = try XCTUnwrap(readResult)
        XCTAssertEqual(read.samples.count, 12_960, "The first 432 day-zero samples precede the month span")

        if case .loaded(let history) = historyState {
            XCTAssertEqual(history.providers.count, 3)
            let lines = history.providers.flatMap(\.lines)
            XCTAssertEqual(lines.count, 6)
            for line in lines {
                XCTAssertEqual(line.segments.count, 30, "The 12-hour sleep gap separates each day's readings")
                let points = line.segments.flatMap { $0 }
                XCTAssertEqual(points.count, 4_320, line.window.rawValue)
                XCTAssertEqual(points.first?.t, expectedFirst, line.window.rawValue)
                XCTAssertEqual(points.last?.t, expectedLast, line.window.rawValue)
            }
            let antigravity = try XCTUnwrap(history.providers.first { $0.provider == .antigravity })
            XCTAssertEqual(antigravity.lines.count, 2)
            XCTAssertFalse(antigravity.lines.contains { $0.window.rawValue.hasPrefix("antigravity.3p") })
        } else {
            XCTFail("Expected loaded history state, got \(String(describing: historyState))")
        }
        print("wrote 13,392, retained \(read.samples.count), built in \(String(format: "%.3f", seconds)) s")
        XCTAssertLessThan(seconds, 0.5, "Read and build took too long: \(seconds) s (budget: 0.5 s)")
    }

    /// Plan 2027-01-01-keep-history-13-months.md. A folder at the 13-month limit must cost no more to read than one at
    /// the old 40-day limit, and the first append of a day, which also prunes, must stay quick. Every provider reads
    /// every 300 s all day, about 640 KB a day. Mark's largest real day was 1.13 MB, but the read time does not depend on
    /// the size of a file that is not opened.
    func testThirteenMonthsOfFilesCostNoMoreThanFortyDays() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QF_TIMING"] == "1", "Requires QF_TIMING=1")

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("timing-13m-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // The new day is 1 April 2027, so the limit is 1 March 2026. The oldest file is one day past it, and the day
        // before it was the last one kept, so this is what a daily append finds.
        let newDay = try XCTUnwrap(FileUsageSampleLog.dayFormatter.date(from: "2027-04-01"))
        let now = newDay.addingTimeInterval(-1)
        let days = (1...397).map { newDay.addingTimeInterval(Double(-$0 * 86_400)) }
        XCTAssertEqual(FileUsageSampleLog.dayFormatter.string(from: try XCTUnwrap(days.last)), "2026-02-28")

        let templates = try Self.fullDayTemplates()
        let fullDay = try Self.encodeFullDay(days[0], templates: templates)
        for day in days.prefix(41) { try Self.write(fullDay, stampedFor: day, in: tempDir) }
        let reader = FileUsageHistoryReader(directory: tempDir)
        let fortyDays = fastestFullRead(reader, now: now)

        for day in days.dropFirst(41) { try Self.write(fullDay, stampedFor: day, in: tempDir) }
        let thirteenMonths = fastestFullRead(reader, now: now)

        let names = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        let bytes = try names.reduce(0) { total, name in
            let attributes = try FileManager.default.attributesOfItem(atPath: tempDir.appendingPathComponent(name).path)
            return total + (try XCTUnwrap(attributes[.size] as? Int, "No size for \(name)"))
        }

        let log = FileUsageSampleLog(directory: tempDir)
        let first = templates[0].sample(at: newDay)
        let clock = ContinuousClock()
        let append = Self.seconds(try clock.measure { try log.append(first) })
        let after = Set(try FileManager.default.contentsOfDirectory(atPath: tempDir.path))
        XCTAssertEqual(after.count, 397, "One new file and one pruned")
        XCTAssertFalse(after.contains("samples-2026-02-28.jsonl"))

        print(String(
            format: "30d read: %.3f s with 41 files, %.3f s with 397. New-day append and prune: %.4f s. Folder: %.1f MB",
            fortyDays, thirteenMonths, append, Double(bytes) / 1_000_000
        ))
        XCTAssertLessThan(thirteenMonths, fortyDays * 1.1 + 0.02, "The files past the span must not slow a read")
        XCTAssertLessThan(append, 0.1, "The first append of a day, with its prune, took too long")
    }

    private struct DayTemplate {
        let provider: ProviderID
        let reading: ProviderReading
        let source: SourceID
        let sourceDisplayName: String

        func sample(at t: Date) -> UsageSample {
            let snapshot = ProviderSnapshot(
                provider: provider, reading: reading, source: source, sourceDisplayName: sourceDisplayName, readAt: t
            )
            return UsageSample(v: 1, t: t, provider: provider, outcome: "live", snapshot: snapshot)
        }
    }

    /// One reading per provider with the window counts the tests above use: Claude 3, Codex 1, Antigravity 4.
    private static func fullDayTemplates() throws -> [DayTemplate] {
        func template(
            _ provider: ProviderID, source: String, name: String, pool: String, windows: [String]
        ) throws -> DayTemplate {
            let pool = QuotaPoolInfo(pool: try QuotaPool(validating: pool), displayName: name)
            let windows = try windows.map { id in
                UsageWindow(
                    id: try WindowID(validating: id), pool: pool.pool, period: .weekly, displayLabel: "7d",
                    used: try Percentage(used: 24.5), resetsAt: Date(timeIntervalSince1970: 1_787_875_200),
                    semantics: .fixedBoundary
                )
            }
            return DayTemplate(
                provider: provider, reading: ProviderReading(windows: windows, pools: [pool]),
                source: try SourceID(validating: source), sourceDisplayName: name
            )
        }
        return [
            try template(.claude, source: "claude.oauth.usage", name: "Claude CLI", pool: "claude.subscription",
                         windows: ["claude.five-hour", "claude.seven-day", "claude.extra"]),
            try template(.codex, source: "codex.oauth.usage", name: "Codex OAuth", pool: "codex.subscription",
                         windows: ["codex.primary"]),
            try template(.antigravity, source: "antigravity.local.probe", name: "Antigravity Loopback", pool: "gemini",
                         windows: ["antigravity.gemini-weekly", "antigravity.gemini-5h",
                                   "antigravity.3p-weekly", "antigravity.3p-5h"]),
        ]
    }

    private struct EncodedDay {
        let day: String
        let lines: String
    }

    /// One day's file, 288 reads of each provider. Every other day is this one with its date changed, because encoding
    /// all 343,008 readings would build a date formatter for each timestamp in them.
    private static func encodeFullDay(_ day: Date, templates: [DayTemplate]) throws -> EncodedDay {
        let encoder = CacheCoding.encoder()
        encoder.outputFormatting = [.sortedKeys]
        var lines = ""
        for read in 0..<288 {
            let t = day.addingTimeInterval(Double(read * 300))
            for template in templates {
                lines += String(decoding: try encoder.encode(template.sample(at: t)), as: UTF8.self) + "\n"
            }
        }
        return EncodedDay(day: FileUsageSampleLog.dayFormatter.string(from: day), lines: lines)
    }

    /// The windows' reset time is on another day, so only the reading times move.
    private static func write(_ encoded: EncodedDay, stampedFor day: Date, in directory: URL) throws {
        let name = FileUsageSampleLog.dayFormatter.string(from: day)
        let lines = encoded.lines.replacingOccurrences(of: "\"\(encoded.day)T", with: "\"\(name)T")
        try Data(lines.utf8).write(to: directory.appendingPathComponent("samples-\(name).jsonl"))
    }

    /// The fastest of five reads, so that another process on the Mac does not decide the comparison. Every read must
    /// return all 30 days of 864 readings: a failed or partial read is quick, and would otherwise win.
    private func fastestFullRead(_ reader: FileUsageHistoryReader, now: Date) -> Double {
        let clock = ContinuousClock()
        var fastest = Double.infinity
        for run in 0...5 {
            var samples = 0, skippedLines = 0, unreadableFiles = 0
            let duration = clock.measure {
                let read = reader.read(span: .month, now: now)
                (samples, skippedLines, unreadableFiles) = (read.samples.count, read.skippedLines, read.unreadableFiles)
            }
            XCTAssertEqual(samples, 25_920, "Run \(run)")
            XCTAssertEqual(skippedLines, 0, "Run \(run)")
            XCTAssertEqual(unreadableFiles, 0, "Run \(run)")
            if run > 0 { fastest = min(fastest, Self.seconds(duration)) }   // run 0 warms the file cache
        }
        return fastest
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
