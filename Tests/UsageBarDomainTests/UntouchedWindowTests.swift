import XCTest
@testable import UsageBarDomain

/// An untouched window: one the source reports at 0% with no reset, because nobody has used it (Antigravity, since
/// 24 Nov 2026). Plan: `docs/superpowers/plans/2026-11-25-antigravity-untouched-window.md`, tests T5 to T8.
final class UntouchedWindowTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let geminiPool = try! QuotaPool(validating: "gemini")
    private let gemini5h = try! WindowID(validating: "antigravity.gemini-5h")
    private let geminiWeekly = try! WindowID(validating: "antigravity.gemini-weekly")

    private func untouched5h() -> UsageWindow {
        .untouched(id: gemini5h, pool: geminiPool, period: .session, displayLabel: "5h")
    }

    private func dated(_ id: WindowID, period: QuotaPeriod, used: Double, resetsAt: Date) throws -> UsageWindow {
        UsageWindow(id: id, pool: geminiPool, period: period, displayLabel: period == .session ? "5h" : "wk",
                    used: try Percentage(used: used), resetsAt: resetsAt, semantics: used == 0 ? .idleRolling : .fixedBoundary)
    }

    private func snapshot(_ provider: ProviderID, _ windows: [UsageWindow], readAt: Date) throws -> ProviderSnapshot {
        ProviderSnapshot(
            provider: provider,
            reading: ProviderReading(windows: windows, pools: [QuotaPoolInfo(pool: geminiPool, displayName: "Gemini Models")]),
            source: try SourceID(validating: "\(provider.rawValue).test"),
            sourceDisplayName: "Test",
            readAt: readAt
        )
    }

    /// Asserts that decoding `json` as a window fails as stored data that is corrupt, with exactly `message`.
    private func assertCorrupt<T: Decodable>(_ type: T.Type, _ json: String, message: String,
                                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try CacheCoding.decoder().decode(type, from: Data(json.utf8)), file: file, line: line) { error in
            guard case DecodingError.dataCorrupted(let context) = error else {
                XCTFail("Expected dataCorrupted, got \(error)", file: file, line: line)
                return
            }
            XCTAssertEqual(context.debugDescription, message, file: file, line: line)
        }
    }

    // MARK: - T5a. Stored form round trip

    func testUntouchedWindowStoresNoResetAndRoundTrips() throws {
        let window = untouched5h()
        XCTAssertNil(window.resetsAt)
        XCTAssertEqual(window.used, .zero)
        XCTAssertEqual(window.semantics, .idleRolling)

        let data = try CacheCoding.encoder().encode(window)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertFalse(object.keys.contains("resetsAt"), "an untouched window's stored form has no resetsAt key")
        XCTAssertEqual(try CacheCoding.decoder().decode(UsageWindow.self, from: data), window)

        let datedWindow = try dated(gemini5h, period: .session, used: 12, resetsAt: now.addingTimeInterval(3600))
        let datedData = try CacheCoding.encoder().encode(datedWindow)
        XCTAssertEqual(try CacheCoding.decoder().decode(UsageWindow.self, from: datedData), datedWindow)
    }

    // MARK: - T5b. Stored form keeps the invariant

    func testStoredWindowWithNoResetMustBeUntouched() {
        let base = #""id":"antigravity.gemini-5h","pool":"gemini","period":"session","displayLabel":"5h""#
        assertCorrupt(UsageWindow.self, #"{\#(base),"used":0,"semantics":"fixedBoundary"}"#,
                      message: "Window antigravity.gemini-5h has no resetsAt with semantics fixedBoundary")
        assertCorrupt(UsageWindow.self, #"{\#(base),"used":5,"semantics":"idleRolling"}"#,
                      message: "Window antigravity.gemini-5h has no resetsAt with used 5.0")
        assertCorrupt(UsageWindow.self, #"{\#(base),"used":0}"#,
                      message: "Window antigravity.gemini-5h has no resetsAt and no semantics")
        assertCorrupt(UsageWindow.self, #"{\#(base),"used":0,"semantics":null}"#,
                      message: "Window antigravity.gemini-5h has no resetsAt and null semantics")
        assertCorrupt(UsageWindow.self, #"{\#(base),"used":0,"semantics":"idleRolling","resetsAt":null}"#,
                      message: "Window antigravity.gemini-5h resetsAt is null")
    }

    // MARK: - T5c. Only Antigravity may store a window with no reset

    func testOnlyAntigravityMayStoreAWindowWithNoReset() throws {
        let claude = try CacheCoding.encoder().encode(try snapshot(.claude, [untouched5h()], readAt: now))
        XCTAssertThrowsError(try CacheCoding.decoder().decode(ProviderSnapshot.self, from: claude)) { error in
            guard case DecodingError.dataCorrupted(let context) = error else {
                XCTFail("Expected dataCorrupted, got \(error)")
                return
            }
            XCTAssertEqual(context.debugDescription,
                           "Window antigravity.gemini-5h has no resetsAt, which only Antigravity may store (provider claude)")
        }

        let antigravity = try snapshot(.antigravity, [untouched5h()], readAt: now)
        let data = try CacheCoding.encoder().encode(antigravity)
        XCTAssertEqual(try CacheCoding.decoder().decode(ProviderSnapshot.self, from: data), antigravity)
    }

    // T5d. A stored untouched window must carry the id the Antigravity decoder would give its pool and period.
    func testStoredUntouchedWindowMustHaveTheIdOfItsPoolAndPeriod() throws {
        // A real Antigravity id on the wrong period.
        let forged = UsageWindow.untouched(id: try WindowID(validating: "antigravity.gemini-5h"), pool: geminiPool,
                                           period: .weekly, displayLabel: "wk")
        let data = try CacheCoding.encoder().encode(try snapshot(.antigravity, [forged], readAt: now))
        XCTAssertThrowsError(try CacheCoding.decoder().decode(ProviderSnapshot.self, from: data)) { error in
            guard case DecodingError.dataCorrupted(let context) = error else {
                XCTFail("Expected dataCorrupted, got \(error)")
                return
            }
            XCTAssertEqual(context.debugDescription,
                           "Window antigravity.gemini-5h has no resetsAt but its id is not antigravity.gemini-weekly")
        }
        // Self-consistent but impossible: Argon sends a weekly window only (Codex re-review, 25 Nov 2026).
        let argonPool = try QuotaPool(validating: "gemini-argon-wtu")
        let argon5h = UsageWindow.untouched(id: try WindowID(validating: "antigravity.gemini-argon-wtu-5h"),
                                            pool: argonPool, period: .session, displayLabel: "5h")
        let argonData = try CacheCoding.encoder().encode(try snapshot(.antigravity, [argon5h], readAt: now))
        XCTAssertThrowsError(try CacheCoding.decoder().decode(ProviderSnapshot.self, from: argonData)) { error in
            guard case DecodingError.dataCorrupted(let context) = error else {
                XCTFail("Expected dataCorrupted, got \(error)")
                return
            }
            XCTAssertEqual(context.debugDescription,
                           "Window antigravity.gemini-argon-wtu-5h has no resetsAt but is not a window Antigravity sends")
        }
        let weekly = UsageWindow.untouched(id: geminiWeekly, pool: geminiPool, period: .weekly, displayLabel: "wk")
        let good = try snapshot(.antigravity, [untouched5h(), weekly], readAt: now)
        XCTAssertEqual(try CacheCoding.decoder().decode(ProviderSnapshot.self, from: CacheCoding.encoder().encode(good)), good)
    }

    // MARK: - T6. Eligibility

    func testUntouchedWindowIsEligibleWhileItsSnapshotIsCurrent() {
        XCTAssertTrue(Eligibility.isEligible(window: untouched5h(), snapshotReadAt: now.addingTimeInterval(-60), now: now))
        XCTAssertFalse(Eligibility.isEligible(window: untouched5h(), snapshotReadAt: now.addingTimeInterval(-3600), now: now),
                       "a stale snapshot withdraws an untouched window like any other")
    }

    // MARK: - T7. History: one input, three outputs

    private func build(_ samples: [UsageSample], end: Date) -> ProviderHistory? {
        let input = HistoryProviderInput(provider: .antigravity, corePool: geminiPool, pollInterval: 300)
        return UsageHistoryBuilder.build(
            samples: samples, span: .day, now: end, registered: [input], known: [input],
            recordingStartedAt: samples.first?.t ?? end, someHistoryUnreadable: false
        ).providers.first
    }

    private func sample(_ t: Date, _ windows: [UsageWindow]) throws -> UsageSample {
        UsageSample(v: 1, t: t, provider: .antigravity, outcome: UsageSample.liveOutcome, snapshot: try snapshot(.antigravity, windows, readAt: t))
    }

    func testHistoryDrawsAnUntouchedWindowAsAReadingWithNoAbsence() throws {
        let times = [0.0, 300, 600].map { now.addingTimeInterval($0) }
        let history = try XCTUnwrap(build(try times.map { try sample($0, [untouched5h()]) }, end: times[2].addingTimeInterval(60)))

        let line = try XCTUnwrap(history.lines.first { $0.window == gemini5h }, "M7a: an untouched window must draw")
        XCTAssertEqual(line.segments.count, 1)
        XCTAssertEqual(line.segments.first?.map(\.used), [.zero, .zero, .zero])
        XCTAssertEqual(line.segments.first?.map(\.resetsAt), [nil, nil, nil])

        XCTAssertEqual(history.events.map(\.kind), Array(repeating: .reading([
            HistoryEventValue(window: gemini5h, label: "5h", used: .zero)
        ]), count: 3), "M7b: each read is a reading event that carries the untouched window")

        XCTAssertEqual(history.explanations, [], "M7c: an untouched window is present, not past its reset")
    }

    // T7b. A used window that comes back untouched was refilled: the old period ended, so the line breaks.
    func testHistoryBreaksTheLineWhenADatedWindowBecomesUntouched() throws {
        let week = try dated(geminiWeekly, period: .weekly, used: 54, resetsAt: now.addingTimeInterval(4 * 86400))
        let refilled = UsageWindow.untouched(id: geminiWeekly, pool: geminiPool, period: .weekly, displayLabel: "wk")
        let history = try XCTUnwrap(build([
            try sample(now, [week]),
            try sample(now.addingTimeInterval(300), [refilled]),
        ], end: now.addingTimeInterval(360)))

        let line = try XCTUnwrap(history.lines.first { $0.window == geminiWeekly })
        XCTAssertEqual(line.segments.map { $0.map(\.used.used) }, [[54], [0]])
    }
}
