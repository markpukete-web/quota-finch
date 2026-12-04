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
}
