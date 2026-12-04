import XCTest
@testable import UsageBarDomain

final class ProviderSnapshotTests: XCTestCase {
    private func reading() throws -> ProviderReading {
        ProviderReading(
            windows: [
                UsageWindow(
                    id: try WindowID(validating: "antigravity.gemini-5h"),
                    pool: try QuotaPool(validating: "gemini"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: 2.03),
                    resetsAt: Date(timeIntervalSince1970: 1_787_000_000.123456)
                )
            ],
            pools: [QuotaPoolInfo(pool: try QuotaPool(validating: "gemini"), displayName: "Gemini Models")]
        )
    }

    /// A reading carries only what the reader observed. Identity and time are
    /// stamped by the coordinator, so an adapter cannot claim to be another
    /// provider or backdate itself into permanent eligibility.
    func testSnapshotTakesIdentityFromItsCaller() throws {
        let readAt = Date(timeIntervalSince1970: 1_786_000_000.5)
        let snapshot = ProviderSnapshot(
            provider: .antigravity,
            reading: try reading(),
            source: try SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity local endpoint",
            readAt: readAt
        )
        XCTAssertEqual(snapshot.provider, .antigravity)
        XCTAssertEqual(snapshot.readAt, readAt)
        XCTAssertEqual(snapshot.windows.count, 1)
        XCTAssertEqual(snapshot.pools.first?.displayName, "Gemini Models")
    }

    func testSnapshotRoundTrips() throws {
        let snapshot = ProviderSnapshot(
            provider: .antigravity,
            reading: try reading(),
            source: try SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity local endpoint",
            readAt: Date(timeIntervalSince1970: 1_786_000_000.5)
        )
        // Default strategy. `.iso8601` truncates to whole seconds, and a
        // clock-created readAt has a fractional part — see the note in
        // UsageWindowTests. The durable cache representation is Plan 2's.
        let decoded = try JSONDecoder().decode(ProviderSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(decoded, snapshot)
        XCTAssertEqual(decoded.readAt.timeIntervalSince1970, 1_786_000_000.5, accuracy: 1e-9)
    }

    /// "Antigravity is not running" is availability, not a network error. The UI
    /// says different things about the two and must be able to tell them apart.
    func testUnavailabilityIsDistinctFromTransportFailure() {
        XCTAssertNotEqual(
            ReadFailure.unavailable(.providerNotRunning),
            ReadFailure.transport("connection refused")
        )
        XCTAssertEqual(ReadFailure.unavailable(.providerNotRunning), .unavailable(.providerNotRunning))
    }

    func testRespondingSourceRoundTripsAndOptionalInReading() throws {
        let sourceID = try SourceID(validating: "antigravity.agy.quota-summary")
        let respSource = RespondingSource(id: sourceID, displayName: "Antigravity CLI (agy)")
        let r = ProviderReading(
            windows: [],
            pools: [],
            respondingSource: respSource
        )
        let encoded = try JSONEncoder().encode(r)
        let decoded = try JSONDecoder().decode(ProviderReading.self, from: encoded)
        XCTAssertEqual(decoded.respondingSource?.id, sourceID)
        XCTAssertEqual(decoded.respondingSource?.displayName, "Antigravity CLI (agy)")

        // Legacy reading without respondingSource decodes as nil
        let legacyJSON = "{\"windows\":[],\"pools\":[]}".data(using: .utf8)!
        let legacyDecoded = try JSONDecoder().decode(ProviderReading.self, from: legacyJSON)
        XCTAssertNil(legacyDecoded.respondingSource)
    }

    func testLegacySnapshotWithoutCreditsDecodesWithNilCredits() throws {
        let legacySnapshotJSON = """
        {
            "provider": "codex",
            "windows": [],
            "pools": [],
            "source": "codex.test",
            "sourceDisplayName": "Codex Test",
            "readAt": 1787762376
        }
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let snapshot = try decoder.decode(ProviderSnapshot.self, from: legacySnapshotJSON)
        XCTAssertNil(snapshot.credits)
    }

    func testSnapshotWithCreditsRoundTrips() throws {
        let sourceID = try SourceID(validating: "codex.oauth")
        let reading = ProviderReading(
            windows: [],
            pools: [],
            credits: .balance("514.4048152500")
        )
        let snapshot = ProviderSnapshot(
            provider: .codex,
            reading: reading,
            source: sourceID,
            sourceDisplayName: "Codex OAuth",
            readAt: Date(timeIntervalSince1970: 1787762376)
        )
        let encoder = JSONEncoder()
        let encoded = try encoder.encode(snapshot)
        let decoder = JSONDecoder()
        let decoded = try decoder.decode(ProviderSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.credits, .balance("514.4048152500"))
    }

    func testSnapshotWithMalformedCreditBalanceFailsToDecode() throws {
        let snapshot = ProviderSnapshot(
            provider: .codex,
            reading: ProviderReading(windows: [], pools: [], credits: .balance("12abc")),
            source: try SourceID(validating: "codex.oauth"),
            sourceDisplayName: "Codex OAuth",
            readAt: Date(timeIntervalSince1970: 1787762376)
        )
        let encoded = try CacheCoding.encoder().encode(snapshot)
        XCTAssertThrowsError(try CacheCoding.decoder().decode(ProviderSnapshot.self, from: encoded)) { error in
            guard case DecodingError.dataCorrupted(let context) = error else {
                return XCTFail("expected dataCorrupted, got \(error)")
            }
            XCTAssertTrue(context.debugDescription.contains("credits.balance"), context.debugDescription)
        }
    }

    /// A rate limit carries an absolute deadline so it survives a restart
    /// without drifting.
    func testRateLimitCarriesAnAbsoluteDeadline() {
        let until = Date(timeIntervalSince1970: 1_787_000_196)
        guard case .rateLimited(let deadline) = ReadFailure.rateLimited(until: until) else {
            return XCTFail("expected rateLimited")
        }
        XCTAssertEqual(deadline, until)
    }

    func testLegacySnapshotJSONWithoutFreeResetsDecodesWithNilFreeResets() throws {
        let json = """
        {
          "provider": "codex",
          "windows": [],
          "pools": [],
          "source": "codex.oauth",
          "sourceDisplayName": "Codex OAuth",
          "readAt": "2026-10-09T00:00:00.000Z"
        }
        """
        let decoded = try CacheCoding.decoder().decode(ProviderSnapshot.self, from: Data(json.utf8))
        XCTAssertNil(decoded.freeResets)
    }

    func testAvailableFreeResetsKeepsMillisecondPrecisionAndOrderThroughCacheCoding() throws {
        let dateWithMicros = Date(timeIntervalSince1970: 1794004382.770779)
        let laterDate = Date(timeIntervalSince1970: 1795000000.000)
        let outOfOrderDates = [laterDate, dateWithMicros]

        let snapshot = ProviderSnapshot(
            provider: .codex,
            reading: ProviderReading(windows: [], pools: [], freeResets: .available(expiries: outOfOrderDates)),
            source: try SourceID(validating: "codex.oauth"),
            sourceDisplayName: "Codex OAuth",
            readAt: Date(timeIntervalSince1970: 1787762376)
        )

        let encoded = try CacheCoding.encoder().encode(snapshot)
        let decoded = try CacheCoding.decoder().decode(ProviderSnapshot.self, from: encoded)

        let expectedRoundedDate = Date(timeIntervalSince1970: 1794004382.771)
        XCTAssertEqual(
            decoded.freeResets,
            .available(expiries: [laterDate, expectedRoundedDate])
        )
    }

    func testUnreadableFreeResetsRoundTripsThroughCacheCoding() throws {
        let snapshot = ProviderSnapshot(
            provider: .codex,
            reading: ProviderReading(windows: [], pools: [], freeResets: .unreadable("HTTP 500")),
            source: try SourceID(validating: "codex.oauth"),
            sourceDisplayName: "Codex OAuth",
            readAt: Date(timeIntervalSince1970: 1787762376)
        )

        let encoded = try CacheCoding.encoder().encode(snapshot)
        let decoded = try CacheCoding.decoder().decode(ProviderSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.freeResets, .unreadable("HTTP 500"))
    }

    func testLegacySnapshotWithoutCloudCreditDecodesToNil() throws {
        let json = """
        {
          "provider": "claude",
          "windows": [],
          "pools": [],
          "source": "claude.desktop",
          "sourceDisplayName": "Claude Desktop",
          "readAt": "2026-10-10T00:00:00.000Z"
        }
        """
        let decoded = try CacheCoding.decoder().decode(ProviderSnapshot.self, from: Data(json.utf8))
        XCTAssertNil(decoded.cloudCredit)
    }

    func testGrantedCloudCreditRoundTripsThroughCacheCoding() throws {
        let wholeSecondExpiry = Date(timeIntervalSince1970: 1793865540)
        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(
                windows: [],
                pools: [],
                cloudCredit: .granted(
                    limitDollars: 300,
                    remainingDollars: 233.33147400000001,
                    expiresAt: wholeSecondExpiry,
                    locked: false
                )
            ),
            source: try SourceID(validating: "claude.desktop"),
            sourceDisplayName: "Claude Desktop",
            readAt: Date(timeIntervalSince1970: 1787762376)
        )

        let encoded = try CacheCoding.encoder().encode(snapshot)
        let decoded = try CacheCoding.decoder().decode(ProviderSnapshot.self, from: encoded)
        XCTAssertEqual(
            decoded.cloudCredit,
            .granted(
                limitDollars: 300,
                remainingDollars: 233.33147400000001,
                expiresAt: wholeSecondExpiry,
                locked: false
            )
        )
    }

    func testNotGrantedCloudCreditRoundTripsThroughCacheCoding() throws {
        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(
                windows: [],
                pools: [],
                cloudCredit: .notGranted
            ),
            source: try SourceID(validating: "claude.desktop"),
            sourceDisplayName: "Claude Desktop",
            readAt: Date(timeIntervalSince1970: 1787762376)
        )

        let encoded = try CacheCoding.encoder().encode(snapshot)
        let decoded = try CacheCoding.decoder().decode(ProviderSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.cloudCredit, CloudCredit.notGranted)
    }

    func testCachedGrantedWithRemainingAboveLimitThrows() {
        let json = """
        {
          "provider": "claude",
          "windows": [],
          "pools": [],
          "source": "claude.desktop",
          "sourceDisplayName": "Claude Desktop",
          "readAt": "2026-10-10T00:00:00.000Z",
          "cloudCredit": {
            "granted": {
              "limitDollars": 300,
              "remainingDollars": 300.01,
              "expiresAt": "2026-11-05T07:59:00.000Z",
              "locked": false
            }
          }
        }
        """
        XCTAssertThrowsError(try CacheCoding.decoder().decode(ProviderSnapshot.self, from: Data(json.utf8))) { error in
            guard case DecodingError.dataCorrupted(let context) = error else {
                return XCTFail("Expected dataCorrupted, got \(error)")
            }
            XCTAssertEqual(context.codingPath.last?.stringValue, "cloudCredit")
        }
    }

    func testCachedGrantedWithLimitAboveCapThrows() {
        let json = """
        {
          "provider": "claude",
          "windows": [],
          "pools": [],
          "source": "claude.desktop",
          "sourceDisplayName": "Claude Desktop",
          "readAt": "2026-10-10T00:00:00.000Z",
          "cloudCredit": {
            "granted": {
              "limitDollars": 1000000.01,
              "remainingDollars": 100,
              "expiresAt": "2026-11-05T07:59:00.000Z",
              "locked": false
            }
          }
        }
        """
        XCTAssertThrowsError(try CacheCoding.decoder().decode(ProviderSnapshot.self, from: Data(json.utf8))) { error in
            guard case DecodingError.dataCorrupted(let context) = error else {
                return XCTFail("Expected dataCorrupted, got \(error)")
            }
            XCTAssertEqual(context.codingPath.last?.stringValue, "cloudCredit")
        }
    }

    func testCachedSnapshotWithInvalidMonthlySpendThrows() {
        let json = """
        {
          "provider": "claude",
          "windows": [],
          "pools": [],
          "source": "claude.desktop",
          "sourceDisplayName": "Claude Desktop",
          "readAt": "2026-10-10T00:00:00.000Z",
          "monthlySpend": {
            "on": {
              "usedMinorUnits": -1,
              "limitMinorUnits": 3500,
              "decimalPlaces": 2,
              "currency": "AUD"
            }
          }
        }
        """
        XCTAssertThrowsError(try CacheCoding.decoder().decode(ProviderSnapshot.self, from: Data(json.utf8))) { error in
            guard case DecodingError.dataCorrupted(let context) = error else {
                return XCTFail("Expected dataCorrupted, got \(error)")
            }
            XCTAssertEqual(context.codingPath.last?.stringValue, "monthlySpend")
        }
    }

    func testCachedSnapshotWithInvalidPurchasedCreditThrows() {
        let json = """
        {
          "provider": "claude",
          "windows": [],
          "pools": [],
          "source": "claude.desktop",
          "sourceDisplayName": "Claude Desktop",
          "readAt": "2026-10-10T00:00:00.000Z",
          "purchasedCredit": {
            "balance": {
              "minorUnits": -1,
              "exponent": 2,
              "currency": "AUD"
            }
          }
        }
        """
        XCTAssertThrowsError(try CacheCoding.decoder().decode(ProviderSnapshot.self, from: Data(json.utf8))) { error in
            guard case DecodingError.dataCorrupted(let context) = error else {
                return XCTFail("Expected dataCorrupted, got \(error)")
            }
            XCTAssertEqual(context.codingPath.last?.stringValue, "purchasedCredit")
        }
    }

    func testCachedSnapshotWithoutSpendOrBalanceDecodesWithBothNil() throws {
        let json = """
        {
          "provider": "claude",
          "windows": [],
          "pools": [],
          "source": "claude.desktop",
          "sourceDisplayName": "Claude Desktop",
          "readAt": "2026-10-10T00:00:00.000Z"
        }
        """
        let snapshot = try CacheCoding.decoder().decode(ProviderSnapshot.self, from: Data(json.utf8))
        XCTAssertNil(snapshot.monthlySpend)
        XCTAssertNil(snapshot.purchasedCredit)
    }
}
