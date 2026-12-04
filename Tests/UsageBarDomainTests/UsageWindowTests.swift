import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

final class UsageWindowTests: XCTestCase {
    private func window(
        id: String = "antigravity.gemini-5h",
        pool: String = "gemini",
        period: QuotaPeriod = .session,
        displayLabel: String = "5h",
        used: Double = 2.03,
        // Fractional, deliberately. A clock-created date has fractional seconds,
        // and a whole-second fixture would let a lossy coding strategy pass.
        resetsAt: Date = Date(timeIntervalSince1970: 1_787_000_000.123456)
    ) throws -> UsageWindow {
        UsageWindow(
            id: try WindowID(validating: id),
            pool: try QuotaPool(validating: pool),
            period: period,
            displayLabel: displayLabel,
            used: try Percentage(used: used),
            resetsAt: resetsAt
        )
    }

    func testHoldsItsParts() throws {
        let w = try window()
        XCTAssertEqual(w.id.rawValue, "antigravity.gemini-5h")
        XCTAssertEqual(w.pool.rawValue, "gemini")
        XCTAssertEqual(w.period, .session)
        XCTAssertEqual(w.displayLabel, "5h")
        XCTAssertEqual(w.used.used, 2.03, accuracy: 1e-9)
    }

    /// Identity is the id, not the display text — display text is presentation
    /// copy and drifts. Two windows differing only in label are still different
    /// values, but a consumer must key on `id`.
    func testIdentityIsTheIdNotTheLabel() throws {
        let a = try window(displayLabel: "5h")
        let b = try window(displayLabel: "Session (5h)")
        XCTAssertEqual(a.id, b.id)
        XCTAssertNotEqual(a, b)
    }

    func testPeriodEncodesAsAStableString() throws {
        XCTAssertEqual(String(data: try JSONEncoder().encode(QuotaPeriod.session), encoding: .utf8), "\"session\"")
        XCTAssertEqual(String(data: try JSONEncoder().encode(QuotaPeriod.weekly), encoding: .utf8), "\"weekly\"")
    }

    /// Default date strategy, and a fractional date on purpose.
    ///
    /// `.iso8601` truncates to whole seconds — verified: 1786000000.123456
    /// encodes to "2026-08-06T07:06:40Z" and decodes back as 1786000000.0, so
    /// exact equality is false. An earlier draft of this test passed only
    /// because its fixture happened to be a whole number of seconds.
    ///
    /// Choosing a durable on-disk date representation is the cache codec's job,
    /// in Plan 2. This test checks the domain type's Codable and nothing else.
    func testWindowRoundTripsWithoutLosingSubSecondPrecision() throws {
        let original = try window()
        let decoded = try JSONDecoder().decode(UsageWindow.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(try XCTUnwrap(decoded.resetsAt).timeIntervalSince1970, 1_787_000_000.123456, accuracy: 1e-9)
    }

    func testPoolInfoRoundTrips() throws {
        let info = QuotaPoolInfo(pool: try QuotaPool(validating: "3p"), displayName: "Claude and GPT models")
        let decoded = try JSONDecoder().decode(QuotaPoolInfo.self, from: JSONEncoder().encode(info))
        XCTAssertEqual(decoded, info)
    }

    /// A cache carrying an illegal percentage must fail the decode, not produce
    /// a plausible gauge. `resetsAt` is a bare number here because the default
    /// date strategy is `.deferredToDate`.
    func testDecodingAWindowWithACorruptPercentageFails() throws {
        let hostile = Data("""
        {"id":"antigravity.gemini-5h","pool":"gemini","period":"session",
         "displayLabel":"5h","used":140,"resetsAt":800000000.5}
        """.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(UsageWindow.self, from: hostile))
    }

    /// The same guard on an identifier: a path-significant id in a cache must
    /// fail the decode rather than becoming a filename.
    func testDecodingAWindowWithAPathSignificantIdFails() throws {
        let hostile = Data("""
        {"id":"../../escape","pool":"gemini","period":"session",
         "displayLabel":"5h","used":2.03,"resetsAt":800000000.5}
        """.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(UsageWindow.self, from: hostile))
    }

    func testUsageWindowCompositeIdentityCombinesPoolPeriodAndId() throws {
        let pool1 = try QuotaPool(validating: "gemini")
        let pool2 = try QuotaPool(validating: "3p")
        let id = try WindowID(validating: "common.window")

        let w1 = UsageWindow(
            id: id,
            pool: pool1,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 10),
            resetsAt: Date()
        )
        let w2 = UsageWindow(
            id: id,
            pool: pool2,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 20),
            resetsAt: Date()
        )
        let w3 = UsageWindow(
            id: id,
            pool: pool1,
            period: .weekly,
            displayLabel: "7d",
            used: try Percentage(used: 30),
            resetsAt: Date()
        )

        XCTAssertEqual(w1.compositeIdentity, "gemini/session/common.window")
        XCTAssertEqual(w2.compositeIdentity, "3p/session/common.window")
        XCTAssertEqual(w3.compositeIdentity, "gemini/weekly/common.window")

        // Disjoint identities across pools and periods even with identical WindowID
        XCTAssertNotEqual(w1.compositeIdentity, w2.compositeIdentity)
        XCTAssertNotEqual(w1.compositeIdentity, w3.compositeIdentity)
        XCTAssertNotEqual(w2.compositeIdentity, w3.compositeIdentity)
    }

    private var legacyCacheFixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/legacy-antigravity-cache.json")
        return try! Data(contentsOf: url)
    }

    private var antigravityQuotaFixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/antigravity-quota-summary.json")
        return try! Data(contentsOf: url)
    }

    func testDecodingLegacyCachedSnapshotWithoutSemanticsYieldsUnknownSemantics() throws {
        let snapshot = try CacheCoding.decoder().decode(ProviderSnapshot.self, from: legacyCacheFixtureData)
        XCTAssertEqual(snapshot.windows.count, 4)
        for window in snapshot.windows {
            XCTAssertEqual(window.semantics, WindowSemantics.unknown, "Legacy cached window '\(window.id.rawValue)' without semantics must decode as .unknown")
        }
    }

    @MainActor
    func testUnknownSemanticsWindowRendersWithNoResetOrCountdown() throws {
        let now = Date(timeIntervalSince1970: 1_787_000_000)
        let unknownWindow = UsageWindow(
            id: try WindowID(validating: "antigravity.3p-5h"),
            pool: try QuotaPool(validating: "3p"),
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 0.0),
            resetsAt: now.addingTimeInterval(3600),
            semantics: .unknown
        )

        let formatted = CoordinatorStatusItem.formatReset(window: unknownWindow, now: now)
        XCTAssertNil(formatted, ".unknown semantics window must omit reset line and countdown entirely")
    }

    func testFreshAntigravityDecodeNeverProducesUnknownSemantics() throws {
        let reading = try AntigravityQuotaDecoder.decode(antigravityQuotaFixtureData)
        XCTAssertFalse(reading.windows.isEmpty)
        for window in reading.windows {
            XCTAssertNotEqual(window.semantics, WindowSemantics.unknown, "Fresh Antigravity decode must never yield .unknown semantics")
        }
    }
}
