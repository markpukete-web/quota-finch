import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders

final class ClaudeUsageDecoderTests: XCTestCase {
    private var fixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/claude-oauth-usage.json")
        return try! Data(contentsOf: url)
    }

    func testDecodesSanitisedFixtureWithBothWindows() throws {
        let reading = try ClaudeUsageDecoder.decode(fixtureData)

        XCTAssertEqual(reading.windows.count, 2)
        XCTAssertEqual(reading.pools.count, 1)

        let pool = reading.pools[0]
        XCTAssertEqual(pool.pool.rawValue, "claude.subscription")
        XCTAssertEqual(pool.displayName, "Claude subscription")

        let fiveHour = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "claude.five-hour" })
        XCTAssertEqual(fiveHour.period, .session)
        XCTAssertEqual(fiveHour.displayLabel, "5h")
        XCTAssertEqual(fiveHour.used.used, 24.5)
        XCTAssertEqual(fiveHour.pool.rawValue, "claude.subscription")

        let sevenDay = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "claude.seven-day" })
        XCTAssertEqual(sevenDay.period, .weekly)
        XCTAssertEqual(sevenDay.displayLabel, "7d")
        XCTAssertEqual(sevenDay.used.used, 50.0)
        XCTAssertEqual(sevenDay.pool.rawValue, "claude.subscription")
    }

    func testDecodesFixtureWithExtraUsageOn() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/claude-desktop-usage-extra-usage-on.json")
        let data = try Data(contentsOf: url)
        let reading = try ClaudeUsageDecoder.decode(data)
        XCTAssertEqual(reading.monthlySpend, .on(usedMinorUnits: 847, limitMinorUnits: 3500, decimalPlaces: 2, currency: "AUD"))
    }

    func testDecodesFiveHourAlone() throws {
        let json = """
        {
            "five_hour": {
                "utilization": 12.0,
                "resets_at": "2026-08-21T18:00:00Z"
            }
        }
        """.data(using: .utf8)!

        let reading = try ClaudeUsageDecoder.decode(json)
        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(reading.windows[0].id.rawValue, "claude.five-hour")
        XCTAssertEqual(reading.windows[0].used.used, 12.0)
    }

    func testDecodesSevenDayAlone() throws {
        let json = """
        {
            "seven_day": {
                "utilization": 88.5,
                "resets_at": "2026-08-28T00:00:00Z"
            }
        }
        """.data(using: .utf8)!

        let reading = try ClaudeUsageDecoder.decode(json)
        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(reading.windows[0].id.rawValue, "claude.seven-day")
        XCTAssertEqual(reading.windows[0].used.used, 88.5)
    }

    func testDecodesSevenDayWhenFiveHourIsNull() throws {
        let json = """
        {
            "five_hour": null,
            "seven_day": {
                "utilization": 75.0,
                "resets_at": "2026-08-28T00:00:00.000000+00:00"
            }
        }
        """.data(using: .utf8)!

        let reading = try ClaudeUsageDecoder.decode(json)
        XCTAssertEqual(reading.windows.count, 1)
        let window = try XCTUnwrap(reading.windows.first)
        XCTAssertEqual(window.id.rawValue, "claude.seven-day")
        XCTAssertEqual(window.period, .weekly)
        XCTAssertEqual(window.displayLabel, "7d")
        XCTAssertEqual(window.used.used, 75.0)
    }

    func testDecodesFiveHourWhenSevenDayIsNull() throws {
        let json = """
        {
            "five_hour": {
                "utilization": 30.0,
                "resets_at": "2026-08-22T01:59:59.771911+00:00"
            },
            "seven_day": null
        }
        """.data(using: .utf8)!

        let reading = try ClaudeUsageDecoder.decode(json)
        XCTAssertEqual(reading.windows.count, 1)
        let window = try XCTUnwrap(reading.windows.first)
        XCTAssertEqual(window.id.rawValue, "claude.five-hour")
        XCTAssertEqual(window.period, .session)
        XCTAssertEqual(window.displayLabel, "5h")
        XCTAssertEqual(window.used.used, 30.0)
    }

    func testRejectsPayloadWithNeitherWindow() {
        let json = "{}".data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(json)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload, got \(error)")
                return
            }
        }
    }

    func testRejectsPayloadWhenBothSupportedWindowsAreNull() {
        let json = """
        {
            "five_hour": null,
            "seven_day": null
        }
        """.data(using: .utf8)!

        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(json)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload, got \(error)")
                return
            }
        }
    }

    func testRejectsPayloadWhenOneWindowIsNullAndOtherIsAbsent() {
        let fiveHourNull = """
        {
            "five_hour": null
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(fiveHourNull)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload, got \(error)")
                return
            }
        }

        let sevenDayNull = """
        {
            "seven_day": null
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(sevenDayNull)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload, got \(error)")
                return
            }
        }
    }

    func testRejectsNonObjectTypesUnderSupportedKeys() {
        let cases: [(String, String)] = [
            ("string", "\"not-an-object\""),
            ("array", "[1, 2, 3]"),
            ("number", "42"),
            ("bool-true", "true"),
            ("bool-false", "false")
        ]

        for (name, value) in cases {
            let jsonFiveHourPaired = """
            {
                "five_hour": \(value),
                "seven_day": {
                    "utilization": 50.0,
                    "resets_at": "2026-08-28T00:00:00+00:00"
                }
            }
            """.data(using: .utf8)!
            XCTAssertThrowsError(try ClaudeUsageDecoder.decode(jsonFiveHourPaired), "Expected failure for five_hour type: \(name)") { error in
                guard case ReadFailure.invalidPayload = error else {
                    XCTFail("Expected invalidPayload for five_hour \(name), got \(error)")
                    return
                }
            }

            let jsonFiveHourAlone = """
            {
                "five_hour": \(value)
            }
            """.data(using: .utf8)!
            XCTAssertThrowsError(try ClaudeUsageDecoder.decode(jsonFiveHourAlone), "Expected failure for lone five_hour type: \(name)") { error in
                guard case ReadFailure.invalidPayload = error else {
                    XCTFail("Expected invalidPayload for lone five_hour \(name), got \(error)")
                    return
                }
            }

            let jsonSevenDayPaired = """
            {
                "five_hour": {
                    "utilization": 20.0,
                    "resets_at": "2026-08-22T01:59:59+00:00"
                },
                "seven_day": \(value)
            }
            """.data(using: .utf8)!
            XCTAssertThrowsError(try ClaudeUsageDecoder.decode(jsonSevenDayPaired), "Expected failure for seven_day type: \(name)") { error in
                guard case ReadFailure.invalidPayload = error else {
                    XCTFail("Expected invalidPayload for seven_day \(name), got \(error)")
                    return
                }
            }

            let jsonSevenDayAlone = """
            {
                "seven_day": \(value)
            }
            """.data(using: .utf8)!
            XCTAssertThrowsError(try ClaudeUsageDecoder.decode(jsonSevenDayAlone), "Expected failure for lone seven_day type: \(name)") { error in
                guard case ReadFailure.invalidPayload = error else {
                    XCTFail("Expected invalidPayload for lone seven_day \(name), got \(error)")
                    return
                }
            }
        }
    }

    func testRejectsWindowWithMissingOrMalformedResetsAt() {
        let missingReset = """
        {
            "five_hour": {
                "utilization": 50.0
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(missingReset))

        let malformedReset = """
        {
            "five_hour": {
                "utilization": 50.0,
                "resets_at": "not-a-date"
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(malformedReset))
    }

    func testDecodesWhenOneWindowHasNullOrAbsentResetsAt() throws {
        // When five_hour has null resets_at, seven_day is decoded alone and five_hour is omitted (not synthesised as 0%)
        let nullFiveHour = """
        {
            "five_hour": {
                "utilization": 30.0,
                "resets_at": null
            },
            "seven_day": {
                "utilization": 50.0,
                "resets_at": "2026-08-28T00:00:00+00:00"
            }
        }
        """.data(using: .utf8)!

        let reading1 = try ClaudeUsageDecoder.decode(nullFiveHour)
        XCTAssertEqual(reading1.windows.count, 1)
        XCTAssertEqual(reading1.windows[0].id.rawValue, "claude.seven-day")
        XCTAssertEqual(reading1.windows[0].used.used, 50.0)

        // When seven_day has null resets_at, five_hour is decoded alone
        let nullSevenDay = """
        {
            "five_hour": {
                "utilization": 30.0,
                "resets_at": "2026-08-22T01:59:59+00:00"
            },
            "seven_day": {
                "utilization": 50.0,
                "resets_at": null
            }
        }
        """.data(using: .utf8)!

        let reading2 = try ClaudeUsageDecoder.decode(nullSevenDay)
        XCTAssertEqual(reading2.windows.count, 1)
        XCTAssertEqual(reading2.windows[0].id.rawValue, "claude.five-hour")
        XCTAssertEqual(reading2.windows[0].used.used, 30.0)

        // When five_hour has absent resets_at, seven_day is decoded alone
        let missingResetFiveHour = """
        {
            "five_hour": {
                "utilization": 30.0
            },
            "seven_day": {
                "utilization": 50.0,
                "resets_at": "2026-08-28T00:00:00+00:00"
            }
        }
        """.data(using: .utf8)!

        let reading3 = try ClaudeUsageDecoder.decode(missingResetFiveHour)
        XCTAssertEqual(reading3.windows.count, 1)
        XCTAssertEqual(reading3.windows[0].id.rawValue, "claude.seven-day")

        // When seven_day has absent resets_at, five_hour is decoded alone
        let missingResetSevenDay = """
        {
            "five_hour": {
                "utilization": 30.0,
                "resets_at": "2026-08-22T01:59:59+00:00"
            },
            "seven_day": {
                "utilization": 50.0
            }
        }
        """.data(using: .utf8)!

        let reading4 = try ClaudeUsageDecoder.decode(missingResetSevenDay)
        XCTAssertEqual(reading4.windows.count, 1)
        XCTAssertEqual(reading4.windows[0].id.rawValue, "claude.five-hour")
    }

    func testRejectsWhenResetsAtIsPresentButUnparseable() {
        let malformedResetFiveHour = """
        {
            "five_hour": {
                "utilization": 30.0,
                "resets_at": "invalid-timestamp"
            },
            "seven_day": {
                "utilization": 50.0,
                "resets_at": "2026-08-28T00:00:00+00:00"
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(malformedResetFiveHour)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload, got \(error)")
                return
            }
        }

        let malformedResetSevenDay = """
        {
            "five_hour": {
                "utilization": 30.0,
                "resets_at": "2026-08-22T01:59:59+00:00"
            },
            "seven_day": {
                "utilization": 50.0,
                "resets_at": "invalid-timestamp"
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(malformedResetSevenDay)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload, got \(error)")
                return
            }
        }
    }

    func testRejectsWhenBothWindowsHaveNullOrAbsentResetsAt() {
        let bothNull = """
        {
            "five_hour": {
                "utilization": 30.0,
                "resets_at": null
            },
            "seven_day": {
                "utilization": 50.0,
                "resets_at": null
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(bothNull)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload, got \(error)")
                return
            }
        }

        let bothAbsent = """
        {
            "five_hour": {
                "utilization": 30.0
            },
            "seven_day": {
                "utilization": 50.0
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(bothAbsent)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload, got \(error)")
                return
            }
        }
    }

    func testAcceptsZeroAndHundredUtilization() throws {
        let json = """
        {
            "five_hour": {
                "utilization": 0.0,
                "resets_at": "2026-08-21T18:00:00Z"
            },
            "seven_day": {
                "utilization": 100.0,
                "resets_at": "2026-08-28T00:00:00Z"
            }
        }
        """.data(using: .utf8)!

        let reading = try ClaudeUsageDecoder.decode(json)
        XCTAssertEqual(reading.windows[0].used.used, 0.0)
        XCTAssertEqual(reading.windows[1].used.used, 100.0)
    }

    func testRejectsOutOfRangeAndNonFiniteUtilization() {
        let negative = """
        {
            "five_hour": {
                "utilization": -1.0,
                "resets_at": "2026-08-21T18:00:00Z"
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(negative))

        let overHundred = """
        {
            "five_hour": {
                "utilization": 100.1,
                "resets_at": "2026-08-21T18:00:00Z"
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(overHundred))

        let nanString = """
        {
            "five_hour": {
                "utilization": "NaN",
                "resets_at": "2026-08-21T18:00:00Z"
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(nanString))
    }

    func testRejectsBooleanUtilization() {
        let boolTrue = """
        {
            "five_hour": {
                "utilization": true,
                "resets_at": "2026-08-21T18:00:00Z"
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(boolTrue))

        let boolFalse = """
        {
            "five_hour": {
                "utilization": false,
                "resets_at": "2026-08-21T18:00:00Z"
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(boolFalse))
    }

    func testParsesTimestampsWithAndWithoutFractionalSeconds() throws {
        let withFraction = """
        {
            "five_hour": {
                "utilization": 10.0,
                "resets_at": "2026-08-21T18:30:00.123Z"
            }
        }
        """.data(using: .utf8)!
        let readingWithFraction = try ClaudeUsageDecoder.decode(withFraction)
        XCTAssertNotNil(readingWithFraction.windows.first?.resetsAt)

        let withoutFraction = """
        {
            "five_hour": {
                "utilization": 10.0,
                "resets_at": "2026-08-21T18:30:00Z"
            }
        }
        """.data(using: .utf8)!
        let readingWithoutFraction = try ClaudeUsageDecoder.decode(withoutFraction)
        XCTAssertNotNil(readingWithoutFraction.windows.first?.resetsAt)
    }

    func testParsesLiveTimestampGrammarWithMicrosecondPrecisionAndOffset() throws {
        let liveTimestamp = "2026-08-22T01:59:59.771911+00:00"
        let parsed = ClaudeUsageDecoder.parseTimestamp(liveTimestamp)
        let date = try XCTUnwrap(parsed)

        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        XCTAssertEqual(components.year, 2026)
        XCTAssertEqual(components.month, 8)
        XCTAssertEqual(components.day, 22)
        XCTAssertEqual(components.hour, 1)
        XCTAssertEqual(components.minute, 59)
        XCTAssertEqual(components.second, 59)

        let json = """
        {
            "five_hour": {
                "utilization": 15.0,
                "resets_at": "\(liveTimestamp)"
            }
        }
        """.data(using: .utf8)!
        let reading = try ClaudeUsageDecoder.decode(json)
        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(reading.windows[0].resetsAt, date)
    }

    func testIgnoresUnknownKeysInPayload() throws {
        let json = """
        {
            "account_id": "acc_123",
            "tier": "max",
            "five_hour": {
                "utilization": 30.0,
                "resets_at": "2026-08-21T18:00:00Z",
                "tokens_used": 150000,
                "extra": true
            },
            "unrelated_object": { "foo": "bar" }
        }
        """.data(using: .utf8)!

        let reading = try ClaudeUsageDecoder.decode(json)
        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(reading.windows[0].used.used, 30.0)
    }

    func testRejectsNonDictionaryJSON() {
        let jsonArray = "[]".data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(jsonArray))

        let garbage = "not json".data(using: .utf8)!
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(garbage))
    }

    // MARK: - Fable Weekly Scoped Pool Tests (Tests 1–11)

    // Test 1: Red first. Capture shape with Fable weekly_scoped limit
    func testFablePoolCaptureShapeDecodesThreeWindowsAndTwoPools() throws {
        let json = """
        {
            "five_hour": {
                "utilization": 38.0,
                "resets_at": "2026-09-24T14:34:16.000000+00:00"
            },
            "seven_day": {
                "utilization": 26.0,
                "resets_at": "2026-09-30T23:34:16.000000+00:00"
            },
            "limits": [
                {
                    "kind": "session",
                    "group": "session",
                    "scope": null,
                    "percent": 2,
                    "is_active": true,
                    "unnamed_key": "some_string"
                },
                {
                    "kind": "weekly_all",
                    "group": "weekly",
                    "scope": null,
                    "percent": 33,
                    "is_active": true,
                    "unnamed_key": "some_string"
                },
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "percent": 31,
                    "resets_at": "2026-09-28T23:34:16.123456+00:00",
                    "is_active": true,
                    "unnamed_key": "some_string",
                    "scope": {
                        "model": {
                            "display_name": "Fable",
                            "id": null
                        },
                        "unnamed_scope": null
                    }
                }
            ]
        }
        """.data(using: .utf8)!

        let reading = try ClaudeUsageDecoder.decode(json)
        XCTAssertEqual(reading.windows.count, 3)
        XCTAssertEqual(reading.pools.count, 2)
        guard reading.pools.count >= 2 else { return }

        XCTAssertEqual(reading.pools[0].pool.rawValue, "claude.subscription")
        XCTAssertEqual(reading.pools[0].displayName, "Claude subscription")

        let fablePool = reading.pools[1]
        XCTAssertEqual(fablePool.displayName, "Fable")
        XCTAssertTrue(fablePool.pool.rawValue.hasPrefix("claude.scoped."))

        let fiveHour = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "claude.five-hour" })
        XCTAssertEqual(fiveHour.used.used, 38.0)

        let sevenDay = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "claude.seven-day" })
        XCTAssertEqual(sevenDay.used.used, 26.0)

        let scopedWin = try XCTUnwrap(reading.windows.first { $0.pool == fablePool.pool })
        XCTAssertEqual(scopedWin.period, .weekly)
        XCTAssertEqual(scopedWin.displayLabel, "7d")
        XCTAssertEqual(scopedWin.used.used, 31.0)
        let expectedReset = ClaudeUsageDecoder.parseTimestamp("2026-09-28T23:34:16.123456+00:00")
        XCTAssertEqual(scopedWin.resetsAt, expectedReset)
    }

    // Test 2: Guard. limits absent, null and [] -> today's reading
    func testLimitsAbsentNullAndEmptyGivesStandardReading() throws {
        let base = """
        {
            "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
            "seven_day": { "utilization": 40.0, "resets_at": "2026-09-30T14:00:00Z" }
        }
        """
        let readingAbsent = try ClaudeUsageDecoder.decode(Data(base.utf8))
        XCTAssertEqual(readingAbsent.windows.count, 2)
        XCTAssertEqual(readingAbsent.pools.count, 1)

        let nullPayload = """
        {
            "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
            "seven_day": { "utilization": 40.0, "resets_at": "2026-09-30T14:00:00Z" },
            "limits": null
        }
        """
        let readingNull = try ClaudeUsageDecoder.decode(Data(nullPayload.utf8))
        XCTAssertEqual(readingNull.windows.count, 2)
        XCTAssertEqual(readingNull.pools.count, 1)

        let emptyPayload = """
        {
            "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
            "seven_day": { "utilization": 40.0, "resets_at": "2026-09-30T14:00:00Z" },
            "limits": []
        }
        """
        let readingEmpty = try ClaudeUsageDecoder.decode(Data(emptyPayload.utf8))
        XCTAssertEqual(readingEmpty.windows.count, 2)
        XCTAssertEqual(readingEmpty.pools.count, 1)
    }

    // Test 3: Guard. Objects that are not recognised are ignored whatever their fields
    func testUnrecognizedLimitsObjectsAreIgnored() throws {
        let payload = """
        {
            "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
            "seven_day": { "utilization": 40.0, "resets_at": "2026-09-30T14:00:00Z" },
            "limits": [
                { "kind": "session", "group": "session", "percent": "invalid", "resets_at": 123 },
                { "kind": "weekly_all", "group": "weekly", "scope": 999, "resets_at": "2026-09-28T23:34:16Z" },
                { "kind": "unknown_future_kind", "junk_data": [1, 2, 3] },
                { "kind": "weekly_scoped", "group": "session", "percent": 50 },
                { "no_kind_here": true, "group": "weekly" }
            ]
        }
        """
        let reading = try ClaudeUsageDecoder.decode(Data(payload.utf8))
        XCTAssertEqual(reading.windows.count, 2)
        XCTAssertEqual(reading.pools.count, 1)
    }

    // Test 4: Red first. limits as {}, "x", 42; and as [null], [42] -> limitsInvalidDetail
    func testInvalidLimitsStructureThrowsLimitsInvalid() {
        let invalidStructures = [
            "{\"five_hour\": {\"utilization\": 10, \"resets_at\": \"2026-09-24T14:00:00Z\"}, \"limits\": {}}",
            "{\"five_hour\": {\"utilization\": 10, \"resets_at\": \"2026-09-24T14:00:00Z\"}, \"limits\": \"x\"}",
            "{\"five_hour\": {\"utilization\": 10, \"resets_at\": \"2026-09-24T14:00:00Z\"}, \"limits\": 42}",
            "{\"five_hour\": {\"utilization\": 10, \"resets_at\": \"2026-09-24T14:00:00Z\"}, \"limits\": [null]}",
            "{\"five_hour\": {\"utilization\": 10, \"resets_at\": \"2026-09-24T14:00:00Z\"}, \"limits\": [42]}"
        ]
        for jsonStr in invalidStructures {
            XCTAssertThrowsError(try ClaudeUsageDecoder.decode(Data(jsonStr.utf8))) { error in
                guard case ReadFailure.invalidPayload(let detail) = error else {
                    return XCTFail("Expected invalidPayload, got \(error)")
                }
                XCTAssertEqual(detail, ClaudeUsageDecoder.limitsInvalidDetail)
            }
        }
    }

    // Test 5: Red first. A recognised entry with invalid fields -> scopedLimitInvalidDetail
    func testRecognizedEntryWithInvalidFieldsThrowsScopedLimitInvalid() {
        let cases: [String] = [
            // percent string
            """
            {"kind":"weekly_scoped","group":"weekly","resets_at":"2026-09-24T14:00:00Z","scope":{"model":{"display_name":"Fable"}},"percent":"31"}
            """,
            // percent boolean
            """
            {"kind":"weekly_scoped","group":"weekly","resets_at":"2026-09-24T14:00:00Z","scope":{"model":{"display_name":"Fable"}},"percent":true}
            """,
            // percent 101
            """
            {"kind":"weekly_scoped","group":"weekly","resets_at":"2026-09-24T14:00:00Z","scope":{"model":{"display_name":"Fable"}},"percent":101}
            """,
            // percent -1
            """
            {"kind":"weekly_scoped","group":"weekly","resets_at":"2026-09-24T14:00:00Z","scope":{"model":{"display_name":"Fable"}},"percent":-1}
            """,
            // resets_at number
            """
            {"kind":"weekly_scoped","group":"weekly","resets_at":1770000000,"scope":{"model":{"display_name":"Fable"}},"percent":31}
            """,
            // resets_at unparseable string
            """
            {"kind":"weekly_scoped","group":"weekly","resets_at":"invalid-date","scope":{"model":{"display_name":"Fable"}},"percent":31}
            """,
            // scope missing
            """
            {"kind":"weekly_scoped","group":"weekly","resets_at":"2026-09-24T14:00:00Z","percent":31}
            """,
            // scope not an object
            """
            {"kind":"weekly_scoped","group":"weekly","resets_at":"2026-09-24T14:00:00Z","scope":"not_object","percent":31}
            """,
            // model missing in scope
            """
            {"kind":"weekly_scoped","group":"weekly","resets_at":"2026-09-24T14:00:00Z","scope":{},"percent":31}
            """,
            // display_name missing
            """
            {"kind":"weekly_scoped","group":"weekly","resets_at":"2026-09-24T14:00:00Z","scope":{"model":{}},"percent":31}
            """,
            // display_name number
            """
            {"kind":"weekly_scoped","group":"weekly","resets_at":"2026-09-24T14:00:00Z","scope":{"model":{"display_name":42}},"percent":31}
            """,
            // display_name empty
            """
            {"kind":"weekly_scoped","group":"weekly","resets_at":"2026-09-24T14:00:00Z","scope":{"model":{"display_name":""}},"percent":31}
            """,
            // display_name only control characters
            """
            {"kind":"weekly_scoped","group":"weekly","resets_at":"2026-09-24T14:00:00Z","scope":{"model":{"display_name":"\\u0007\\u0008"}},"percent":31}
            """,
            // model.id number
            """
            {"kind":"weekly_scoped","group":"weekly","resets_at":"2026-09-24T14:00:00Z","scope":{"model":{"display_name":"Fable","id":123}},"percent":31}
            """,
            // model.id whitespace only
            """
            {"kind":"weekly_scoped","group":"weekly","resets_at":"2026-09-24T14:00:00Z","scope":{"model":{"display_name":"Fable","id":"   "}},"percent":31}
            """
        ]

        for entryJSON in cases {
            let fullJSON = """
            {
                "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
                "limits": [ \(entryJSON) ]
            }
            """
            XCTAssertThrowsError(try ClaudeUsageDecoder.decode(Data(fullJSON.utf8))) { error in
                guard case ReadFailure.invalidPayload(let detail) = error else {
                    return XCTFail("Expected invalidPayload, got \(error) for entry: \(entryJSON)")
                }
                XCTAssertEqual(detail, ClaudeUsageDecoder.scopedLimitInvalidDetail)
            }
        }
    }

    // Test 6: Guard. Recognised entry with resets_at null or missing, scope {} -> skipped
    func testRecognizedEntryWithNullOrMissingResetsAtSkippedWithoutCheckingScope() throws {
        let payload = """
        {
            "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
            "limits": [
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": null,
                    "scope": {}
                },
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "scope": {}
                }
            ]
        }
        """
        let reading = try ClaudeUsageDecoder.decode(Data(payload.utf8))
        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(reading.pools.count, 1)
    }

    // Test 7: Guard. All-models scopes -> ignored
    func testAllModelsScopesAreIgnored() throws {
        let payload = """
        {
            "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
            "limits": [
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": 30,
                    "scope": { "model": { "display_name": "All models" } }
                },
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": 30,
                    "scope": { "model": { "display_name": "all_models" } }
                },
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": 30,
                    "scope": { "model": { "display_name": "Something", "id": "all-models" } }
                },
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": 30,
                    "scope": { "model": { "display_name": "Something Else", "id": "claude-all-models" } }
                }
            ]
        }
        """
        let reading = try ClaudeUsageDecoder.decode(Data(payload.utf8))
        XCTAssertEqual(reading.windows.count, 1)
        XCTAssertEqual(reading.pools.count, 1)
    }

    // Test 8: Red first. Scoped limits identity and duplicate handling
    func testScopedLimitsIdentityAndDuplicateHandling() throws {
        // Two entries with same display name but different model IDs -> 2 scoped pools
        let validTwo = """
        {
            "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
            "seven_day": { "utilization": 40.0, "resets_at": "2026-09-30T14:00:00Z" },
            "limits": [
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": 25,
                    "scope": { "model": { "display_name": "Fable", "id": "model-1" } }
                },
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": 50,
                    "scope": { "model": { "display_name": "Fable", "id": "model-2" } }
                }
            ]
        }
        """
        let reading = try ClaudeUsageDecoder.decode(Data(validTwo.utf8))
        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(reading.pools.count, 3)

        // Duplicate pool id (same model.id) -> throws scopedLimitInvalidDetail
        let duplicateID = """
        {
            "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
            "limits": [
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": 25,
                    "scope": { "model": { "display_name": "Fable A", "id": "same-id" } }
                },
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": 50,
                    "scope": { "model": { "display_name": "Fable B", "id": "same-id" } }
                }
            ]
        }
        """
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(Data(duplicateID.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(detail, ClaudeUsageDecoder.scopedLimitInvalidDetail)
        }
    }

    // Test 9: Red first. Scoped limits count bounds
    func testScopedLimitsCountBounds() throws {
        func makeEntry(index: Int, reset: String?) -> String {
            let resetPart = reset.map { "\"resets_at\": \"\($0)\"," } ?? "\"resets_at\": null,"
            return """
            {
                "kind": "weekly_scoped",
                "group": "weekly",
                \(resetPart)
                "percent": 10,
                "scope": { "model": { "display_name": "Model \(index)", "id": "model-\(index)" } }
            }
            """
        }

        // 4 scoped entries + 2 core -> 6 windows, 5 pools
        let fourEntries = (1...4).map { makeEntry(index: $0, reset: "2026-09-28T23:34:16Z") }.joined(separator: ",")
        let fourJSON = """
        {
            "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
            "seven_day": { "utilization": 40.0, "resets_at": "2026-09-30T14:00:00Z" },
            "limits": [ \(fourEntries) ]
        }
        """
        let readingFour = try ClaudeUsageDecoder.decode(Data(fourJSON.utf8))
        XCTAssertEqual(readingFour.windows.count, 6)
        XCTAssertEqual(readingFour.pools.count, 5)

        // 5 scoped entries -> throws scopedLimitCountDetail
        let fiveEntries = (1...5).map { makeEntry(index: $0, reset: "2026-09-28T23:34:16Z") }.joined(separator: ",")
        let fiveJSON = """
        {
            "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
            "seven_day": { "utilization": 40.0, "resets_at": "2026-09-30T14:00:00Z" },
            "limits": [ \(fiveEntries) ]
        }
        """
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(Data(fiveJSON.utf8))) { error in
            guard case ReadFailure.unsupportedPayload(let detail) = error else {
                return XCTFail("Expected unsupportedPayload, got \(error)")
            }
            XCTAssertEqual(detail, ClaudeUsageDecoder.scopedLimitCountDetail)
        }

        // 5 scoped entries where one has null reset -> 4 active windows + 2 core -> 6 windows, 5 pools
        let fiveWithOneNull = (1...4).map { makeEntry(index: $0, reset: "2026-09-28T23:34:16Z") } + [makeEntry(index: 5, reset: nil)]
        let fiveNullJSON = """
        {
            "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
            "seven_day": { "utilization": 40.0, "resets_at": "2026-09-30T14:00:00Z" },
            "limits": [ \(fiveWithOneNull.joined(separator: ",")) ]
        }
        """
        let readingFiveNull = try ClaudeUsageDecoder.decode(Data(fiveNullJSON.utf8))
        XCTAssertEqual(readingFiveNull.windows.count, 6)
        XCTAssertEqual(readingFiveNull.pools.count, 5)
    }

    // Test 10: Guard. Fable entry with neither five_hour nor seven_day -> throws invalidPayload
    func testFableEntryWithoutCoreWindowsThrowsCoreWindowMissing() {
        let json = """
        {
            "limits": [
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": 31,
                    "scope": { "model": { "display_name": "Fable" } }
                }
            ]
        }
        """.data(using: .utf8)!

        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(json)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(detail, "Neither five_hour nor seven_day window was found in payload")
        }
    }

    // Test 11: Red first. Scoped limits byte cap
    func testScopedLimitsByteCap() throws {
        // 50 "€" -> 41 "€" + "…"
        let fiftyEuro = String(repeating: "€", count: 50)
        let jsonFiftyEuro = """
        {
            "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
            "limits": [
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": 30,
                    "scope": { "model": { "display_name": "\(fiftyEuro)" } }
                }
            ]
        }
        """
        let readingEuro = try ClaudeUsageDecoder.decode(Data(jsonFiftyEuro.utf8))
        let expectedEuroName = String(repeating: "€", count: 41) + "…"
        XCTAssertEqual(readingEuro.pools.count, 2)
        guard readingEuro.pools.count >= 2 else { return }
        XCTAssertEqual(readingEuro.pools[1].displayName, expectedEuroName)
        XCTAssertEqual(expectedEuroName.utf8.count, 126)

        // "F" + 700 combining accents (1 Character, 1401 bytes) -> "…"
        let fWithAccents = "F" + String(repeating: "\u{0301}", count: 700)
        let jsonAccents = """
        {
            "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
            "limits": [
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": 30,
                    "scope": { "model": { "display_name": "\(fWithAccents)" } }
                }
            ]
        }
        """
        let readingAccents = try ClaudeUsageDecoder.decode(Data(jsonAccents.utf8))
        XCTAssertEqual(readingAccents.pools.count, 2)
        guard readingAccents.pools.count >= 2 else { return }
        XCTAssertEqual(readingAccents.pools[1].displayName, "…")

        // Exactly 128 bytes -> unchanged (<= 80 characters so sanitizeDisplayString leaves it untouched)
        let exactly128 = String(repeating: "/", count: 64) + String(repeating: "\u{1D509}", count: 16)
        let json128 = """
        {
            "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
            "limits": [
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": 30,
                    "scope": { "model": { "display_name": "\(exactly128)" } }
                }
            ]
        }
        """
        let reading128 = try ClaudeUsageDecoder.decode(Data(json128.utf8))
        XCTAssertEqual(reading128.pools.count, 2)
        guard reading128.pools.count >= 2 else { return }
        XCTAssertEqual(reading128.pools[1].displayName, exactly128)

        // Differ only after byte 125 -> same truncated display name, but different pool IDs
        let name1 = String(repeating: "€", count: 41) + "ab" + "x" + "€"
        let name2 = String(repeating: "€", count: 41) + "ab" + "y" + "€"
        let jsonDiffAfter125 = """
        {
            "five_hour": { "utilization": 20.0, "resets_at": "2026-09-24T14:00:00Z" },
            "limits": [
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": 30,
                    "scope": { "model": { "display_name": "\(name1)" } }
                },
                {
                    "kind": "weekly_scoped",
                    "group": "weekly",
                    "resets_at": "2026-09-28T23:34:16Z",
                    "percent": 30,
                    "scope": { "model": { "display_name": "\(name2)" } }
                }
            ]
        }
        """
        let readingDiff = try ClaudeUsageDecoder.decode(Data(jsonDiffAfter125.utf8))
        XCTAssertEqual(readingDiff.pools.count, 3)
        guard readingDiff.pools.count >= 3 else { return }
        XCTAssertNotEqual(readingDiff.pools[1].pool, readingDiff.pools[2].pool)
        XCTAssertEqual(readingDiff.pools[1].displayName, readingDiff.pools[2].displayName)
    }

    func testIsCoreWindowID() {
        XCTAssertTrue(ClaudeUsageDecoder.isCoreWindowID("claude.five-hour"))
        XCTAssertTrue(ClaudeUsageDecoder.isCoreWindowID("claude.seven-day"))
        XCTAssertFalse(ClaudeUsageDecoder.isCoreWindowID("claude.scoped.0123456789abcdef0123456789abcdef01234567.weekly"))
        XCTAssertFalse(ClaudeUsageDecoder.isCoreWindowID("claude.other"))
        XCTAssertFalse(ClaudeUsageDecoder.isCoreWindowID(""))
    }

    func testDecodesFixtureWithCloudCredit() throws {
        let fixtureUrl = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/claude-desktop-usage-cloud-credit.json")
        let fixtureData = try Data(contentsOf: fixtureUrl)
        let reading = try ClaudeUsageDecoder.decode(fixtureData)

        let formatter = ISO8601DateFormatter()
        let expectedExpiry = formatter.date(from: "2026-11-05T07:59:00Z")!

        XCTAssertEqual(
            reading.cloudCredit,
            .granted(
                limitDollars: 300,
                remainingDollars: 233.33147400000001,
                expiresAt: expectedExpiry,
                locked: false
            )
        )
    }

    private func makeFullClaudeJSON(iguanaNecktie: String?) -> String {
        let creditPart = iguanaNecktie.map { ",\n  \"iguana_necktie\": \($0)" } ?? ""
        return """
        {
          "five_hour": {
            "utilization": 25.0,
            "resets_at": "2026-10-10T02:00:00Z"
          },
          "seven_day": {
            "utilization": 42.0,
            "resets_at": "2026-10-12T21:00:00Z"
          }\(creditPart)
        }
        """
    }

    private func assertCloudCreditInvalid(_ jsonStr: String) {
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(Data(jsonStr.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(detail, ClaudeUsageDecoder.cloudCreditInvalidDetail)
        }
    }

    func testCloudCreditAbsentAndNullGivesNotGranted() throws {
        let readingAbsent = try ClaudeUsageDecoder.decode(Data(makeFullClaudeJSON(iguanaNecktie: nil).utf8))
        XCTAssertEqual(readingAbsent.cloudCredit, CloudCredit.notGranted)

        let readingNull = try ClaudeUsageDecoder.decode(Data(makeFullClaudeJSON(iguanaNecktie: "null").utf8))
        XCTAssertEqual(readingNull.cloudCredit, CloudCredit.notGranted)
    }

    func testCloudCreditLockedReasons() throws {
        let formatter = ISO8601DateFormatter()
        let expectedExpiry = formatter.date(from: "2026-11-05T07:59:00Z")!

        let jsonStringReason = makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 300,
          "remaining_dollars": 100,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": "payment_failed"
        }
        """)
        let readingStringReason = try ClaudeUsageDecoder.decode(Data(jsonStringReason.utf8))
        XCTAssertEqual(
            readingStringReason.cloudCredit,
            .granted(limitDollars: 300, remainingDollars: 100, expiresAt: expectedExpiry, locked: true)
        )

        let jsonEmptyReason = makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 300,
          "remaining_dollars": 100,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": ""
        }
        """)
        let readingEmptyReason = try ClaudeUsageDecoder.decode(Data(jsonEmptyReason.utf8))
        XCTAssertEqual(
            readingEmptyReason.cloudCredit,
            .granted(limitDollars: 300, remainingDollars: 100, expiresAt: expectedExpiry, locked: true)
        )
    }

    func testCloudCreditExtraKeysIgnored() throws {
        let formatter = ISO8601DateFormatter()
        let expectedExpiry = formatter.date(from: "2026-11-05T07:59:00Z")!

        let json = makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 300,
          "remaining_dollars": 100,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": null,
          "used_dollars": 150,
          "extra_unknown_key": "some_value"
        }
        """)
        let reading = try ClaudeUsageDecoder.decode(Data(json.utf8))
        XCTAssertEqual(
            reading.cloudCredit,
            .granted(limitDollars: 300, remainingDollars: 100, expiresAt: expectedExpiry, locked: false)
        )
    }

    func testCloudCreditBounds() throws {
        let formatter = ISO8601DateFormatter()
        let expectedExpiry = formatter.date(from: "2026-11-05T07:59:00Z")!

        let jsonValidBounds = makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 1000000,
          "remaining_dollars": 0,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": null
        }
        """)
        let reading = try ClaudeUsageDecoder.decode(Data(jsonValidBounds.utf8))
        XCTAssertEqual(
            reading.cloudCredit,
            .granted(limitDollars: 1000000, remainingDollars: 0, expiresAt: expectedExpiry, locked: false)
        )

        let jsonLimitExceeded = makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 1000000.01,
          "remaining_dollars": 0,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": null
        }
        """)
        assertCloudCreditInvalid(jsonLimitExceeded)
    }

    func testCloudCreditNotAnObjectThrows() {
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: "\"string_instead_of_object\""))
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: "123"))
    }

    func testCloudCreditLimitDollarsMissingThrows() {
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: """
        {
          "remaining_dollars": 100,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": null
        }
        """))
    }

    func testCloudCreditLimitDollarsZeroThrows() {
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 0,
          "remaining_dollars": 0,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": null
        }
        """))
    }

    func testCloudCreditLimitDollarsNegativeThrows() {
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": -10,
          "remaining_dollars": 0,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": null
        }
        """))
    }

    func testCloudCreditLimitDollarsStringThrows() {
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": "300",
          "remaining_dollars": 100,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": null
        }
        """))
    }

    func testCloudCreditLimitDollarsTrueThrows() {
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": true,
          "remaining_dollars": 100,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": null
        }
        """))
    }

    func testCloudCreditRemainingDollarsMissingThrows() {
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 300,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": null
        }
        """))
    }

    func testCloudCreditRemainingDollarsNegativeThrows() {
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 300,
          "remaining_dollars": -1,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": null
        }
        """))
    }

    func testCloudCreditRemainingDollarsAboveLimitThrows() {
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 300,
          "remaining_dollars": 300.01,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": null
        }
        """))
    }

    func testCloudCreditRemainingDollarsFalseThrows() {
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 300,
          "remaining_dollars": false,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": null
        }
        """))
    }

    func testCloudCreditResetsAtMissingThrows() {
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 300,
          "remaining_dollars": 100,
          "locked_reason": null
        }
        """))
    }

    func testCloudCreditResetsAtNullThrows() {
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 300,
          "remaining_dollars": 100,
          "resets_at": null,
          "locked_reason": null
        }
        """))
    }

    func testCloudCreditResetsAtNotTimestampThrows() {
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 300,
          "remaining_dollars": 100,
          "resets_at": "not-a-timestamp",
          "locked_reason": null
        }
        """))
    }

    func testCloudCreditLockedReasonMissingThrows() {
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 300,
          "remaining_dollars": 100,
          "resets_at": "2026-11-05T07:59:00Z"
        }
        """))
    }

    func testCloudCreditLockedReasonNumberThrows() {
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 300,
          "remaining_dollars": 100,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": 42
        }
        """))
    }

    func testBadCreditWithValidWindowsRejectsReading() {
        // Valid five_hour and seven_day windows present, but bad credit object rejects whole reading
        assertCloudCreditInvalid(makeFullClaudeJSON(iguanaNecktie: """
        {
          "limit_dollars": 300,
          "remaining_dollars": 350,
          "resets_at": "2026-11-05T07:59:00Z",
          "locked_reason": null
        }
        """))
    }

    // MARK: - Extra Usage Tests

    private func makeFullClaudeExtraUsageJSON(extraUsage: String?) -> String {
        let extraPart = extraUsage.map { ",\n  \"extra_usage\": \($0)" } ?? ""
        return """
        {
          "five_hour": {
            "utilization": 25.0,
            "resets_at": "2026-10-10T02:00:00Z"
          },
          "seven_day": {
            "utilization": 42.0,
            "resets_at": "2026-10-12T21:00:00Z"
          }\(extraPart)
        }
        """
    }

    private func assertExtraUsageInvalid(_ jsonStr: String, detail: String) {
        XCTAssertThrowsError(try ClaudeUsageDecoder.decode(Data(jsonStr.utf8))) { error in
            guard case ReadFailure.invalidPayload(let errDetail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(errDetail, detail)
        }
    }

    func testDecodesExtraUsageOff() throws {
        let json = makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": false,
          "monthly_limit": null,
          "used_credits": null,
          "currency": null
        }
        """)
        let reading = try ClaudeUsageDecoder.decode(Data(json.utf8))
        XCTAssertEqual(reading.monthlySpend, .off)
    }

    func testDecodesExtraUsageAbsentAndNullGivesNil() throws {
        let jsonAbsent = makeFullClaudeExtraUsageJSON(extraUsage: nil)
        let readingAbsent = try ClaudeUsageDecoder.decode(Data(jsonAbsent.utf8))
        XCTAssertNil(readingAbsent.monthlySpend)

        let jsonNull = makeFullClaudeExtraUsageJSON(extraUsage: "null")
        let readingNull = try ClaudeUsageDecoder.decode(Data(jsonNull.utf8))
        XCTAssertNil(readingNull.monthlySpend)
    }

    func testExtraUsageArrayThrowsInvalidObject() {
        assertExtraUsageInvalid(
            makeFullClaudeExtraUsageJSON(extraUsage: "[]"),
            detail: ClaudeUsageDecoder.extraUsageInvalidObjectDetail
        )
    }

    func testExtraUsageIsEnabledMissingThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "monthly_limit": 3500,
          "used_credits": 847,
          "currency": "AUD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidEnabledDetail)
    }

    func testExtraUsageIsEnabledOneThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": 1,
          "monthly_limit": 3500,
          "used_credits": 847,
          "currency": "AUD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidEnabledDetail)
    }

    func testExtraUsageIsEnabledStringTrueThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": "true",
          "monthly_limit": 3500,
          "used_credits": 847,
          "currency": "AUD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidEnabledDetail)
    }

    func testExtraUsageCurrencyNullThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 3500,
          "used_credits": 847,
          "currency": null,
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidCurrencyDetail)
    }

    func testExtraUsageCurrencyLowercaseThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 3500,
          "used_credits": 847,
          "currency": "aud",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidCurrencyDetail)
    }

    func testExtraUsageCurrencyWrongLengthThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 3500,
          "used_credits": 847,
          "currency": "AUDD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidCurrencyDetail)
    }

    func testExtraUsageDecimalPlacesMissingThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 3500,
          "used_credits": 847,
          "currency": "AUD"
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidScaleDetail)
    }

    func testExtraUsageDecimalPlacesFractionThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 3500,
          "used_credits": 847,
          "currency": "AUD",
          "decimal_places": 2.5
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidScaleDetail)
    }

    func testExtraUsageDecimalPlacesTrueThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 3500,
          "used_credits": 847,
          "currency": "AUD",
          "decimal_places": true
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidScaleDetail)
    }

    func testExtraUsageDecimalPlacesFiveThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 3500,
          "used_credits": 847,
          "currency": "AUD",
          "decimal_places": 5
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidScaleDetail)
    }

    func testExtraUsageMonthlyLimitMissingThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "used_credits": 847,
          "currency": "AUD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidLimitDetail)
    }

    func testExtraUsageMonthlyLimitNegativeThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": -1,
          "used_credits": 847,
          "currency": "AUD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidLimitDetail)
    }

    func testExtraUsageMonthlyLimitTrueThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": true,
          "used_credits": 847,
          "currency": "AUD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidLimitDetail)
    }

    func testExtraUsageMonthlyLimitStringThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": "847",
          "used_credits": 847,
          "currency": "AUD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidLimitDetail)
    }

    func testExtraUsageMonthlyLimitOverBoundThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 10000000000,
          "used_credits": 847,
          "currency": "AUD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidLimitDetail)
    }

    func testExtraUsageMonthlyLimitFractionThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 3500.5,
          "used_credits": 847,
          "currency": "AUD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidLimitDetail)
    }

    func testExtraUsageMonthlyLimitTinyFractionRejectedAsNotWhole() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 3500.00000000000001,
          "used_credits": 847,
          "currency": "AUD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidLimitDetail)
    }

    func testExtraUsageUsedCreditsMissingThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 3500,
          "currency": "AUD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidUsedDetail)
    }

    func testExtraUsageUsedCreditsNegativeThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 3500,
          "used_credits": -1,
          "currency": "AUD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidUsedDetail)
    }

    func testExtraUsageUsedCreditsTrueThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 3500,
          "used_credits": true,
          "currency": "AUD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidUsedDetail)
    }

    func testExtraUsageUsedCreditsStringThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 3500,
          "used_credits": "847",
          "currency": "AUD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidUsedDetail)
    }

    func testExtraUsageUsedCreditsOverBoundThrows() {
        assertExtraUsageInvalid(makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 3500,
          "used_credits": 10000000000,
          "currency": "AUD",
          "decimal_places": 2
        }
        """), detail: ClaudeUsageDecoder.extraUsageInvalidUsedDetail)
    }

    func testExtraUsageUsedCreditsCanExceedLimit() throws {
        let json = makeFullClaudeExtraUsageJSON(extraUsage: """
        {
          "is_enabled": true,
          "monthly_limit": 3500,
          "used_credits": 4100,
          "currency": "AUD",
          "decimal_places": 2
        }
        """)
        let reading = try ClaudeUsageDecoder.decode(Data(json.utf8))
        XCTAssertEqual(reading.monthlySpend, .on(usedMinorUnits: 4100, limitMinorUnits: 3500, decimalPlaces: 2, currency: "AUD"))
    }

    func testExtraUsageRoundingAtIngress() throws {
        let cases: [(String, Int)] = [
            ("847.00000000000001", 848),
            ("847.000000000000000001", 848),
            ("847.0", 847),
            ("847", 847),
            ("847.4", 848),
            ("0", 0),
            ("0.0000001", 1)
        ]
        for (usedStr, expected) in cases {
            let json = makeFullClaudeExtraUsageJSON(extraUsage: """
            {
              "is_enabled": true,
              "monthly_limit": 3500,
              "used_credits": \(usedStr),
              "currency": "AUD",
              "decimal_places": 2
            }
            """)
            let reading = try ClaudeUsageDecoder.decode(Data(json.utf8))
            XCTAssertEqual(
                reading.monthlySpend,
                .on(usedMinorUnits: expected, limitMinorUnits: 3500, decimalPlaces: 2, currency: "AUD"),
                "Failed for used: \(usedStr)"
            )
        }
    }

    // Codex P2 on PR #14 (13 Oct): Decimal keeps 38 significant digits and rounds a longer token silently. With the
    // fixture's figure, 847.0…01 with fifty zeros reads as exactly 847 and would show A$8.47 instead of A$8.48. The
    // scanner refuses a number past 30.
    func testNumberPastThirtySignificantDigitsRejectsWholeReading() throws {
        func body(used: String) -> Data {
            Data(makeFullClaudeExtraUsageJSON(extraUsage: """
            {"is_enabled": true, "monthly_limit": 3500, "used_credits": \(used), "currency": "AUD", "decimal_places": 2}
            """).utf8)
        }
        let codexToken = "847." + String(repeating: "0", count: 50) + "1"
        let thirtyOne = "847." + String(repeating: "0", count: 27) + "1"
        for used in [codexToken, thirtyOne] {
            XCTAssertThrowsError(try ClaudeUsageDecoder.decode(body(used: used)), "used: \(used)") { error in
                XCTAssertEqual(error as? ReadFailure, .invalidPayload(ClaudeUsageDecoder.numberTooLongDetail))
            }
        }

        // Thirty digits still decode exactly, and round up as any fraction does.
        let thirty = "847." + String(repeating: "0", count: 26) + "1"
        XCTAssertEqual(
            try ClaudeUsageDecoder.decode(body(used: thirty)).monthlySpend,
            .on(usedMinorUnits: 848, limitMinorUnits: 3500, decimalPlaces: 2, currency: "AUD")
        )

        // Leading zeros and exponent digits are not significant, and digits inside a string are not a number.
        let leadingZeros = "0." + String(repeating: "0", count: 40) + "1"
        XCTAssertEqual(
            try ClaudeUsageDecoder.decode(body(used: leadingZeros)).monthlySpend,
            .on(usedMinorUnits: 1, limitMinorUnits: 3500, decimalPlaces: 2, currency: "AUD")
        )
        XCTAssertEqual(
            try ClaudeUsageDecoder.decode(body(used: "8.47" + String(repeating: "0", count: 26) + "1E2")).monthlySpend,
            .on(usedMinorUnits: 848, limitMinorUnits: 3500, decimalPlaces: 2, currency: "AUD")
        )
        let longString = Data(#"{"five_hour": {"utilization": 25.0, "resets_at": "2026-10-10T02:00:00Z"}, "note": "\#(codexToken)"}"#.utf8)
        XCTAssertNoThrow(try ClaudeUsageDecoder.decode(longString))
    }

    // Codex P2 on PR #14 (13 Oct, third finding): a switched-off block reads as `.off` without its other fields, so a
    // long number in one of them must not withdraw the reading. Each of the three exact fields holds 31 digits in turn.
    func testLongNumberInSwitchedOffBlockReadsOff() throws {
        let thirtyOne = "847." + String(repeating: "0", count: 27) + "1"
        let blocks = [
            #"{"is_enabled": false, "monthly_limit": 3500, "used_credits": \#(thirtyOne), "currency": "AUD", "decimal_places": 2}"#,
            #"{"is_enabled": false, "monthly_limit": \#(thirtyOne), "used_credits": 0, "currency": "AUD", "decimal_places": 2}"#,
            #"{"is_enabled": false, "monthly_limit": 3500, "used_credits": 0, "currency": "AUD", "decimal_places": \#(thirtyOne)}"#
        ]
        for block in blocks {
            let reading = try ClaudeUsageDecoder.decode(Data(makeFullClaudeExtraUsageJSON(extraUsage: block).utf8))
            XCTAssertEqual(reading.monthlySpend, .off, block)
        }
    }

    // Codex P2 on PR #14, second finding: the length check covers only the fields read as Decimal. A long number in a field
    // the decoder ignores, or in a window it reads as a double, must not withdraw the reading. The same key name at
    // another path is not the field either.
    func testLongNumberOutsideTheExactFieldsIsRead() throws {
        let long = "847." + String(repeating: "0", count: 50) + "1"
        let spend = #"{"is_enabled": true, "monthly_limit": 3500, "used_credits": 847, "currency": "AUD", "decimal_places": 2"#
        let bodies = [
            #"{"five_hour": {"utilization": 25.0, "resets_at": "2026-10-10T02:00:00Z"}, "request_id": \#(long), "extra_usage": \#(spend)}}"#,
            #"{"five_hour": {"utilization": 25.0, "resets_at": "2026-10-10T02:00:00Z"}, "used_credits": \#(long), "extra_usage": \#(spend)}}"#,
            #"{"five_hour": {"utilization": 25.0, "resets_at": "2026-10-10T02:00:00Z"}, "extra_usage": \#(spend), "internal": \#(long)}}"#,
            #"{"five_hour": {"utilization": 25.\#(String(repeating: "0", count: 40)), "resets_at": "2026-10-10T02:00:00Z"}, "extra_usage": \#(spend)}}"#
        ]
        for body in bodies {
            let reading = try ClaudeUsageDecoder.decode(Data(body.utf8))
            XCTAssertEqual(reading.monthlySpend, .on(usedMinorUnits: 847, limitMinorUnits: 3500, decimalPlaces: 2, currency: "AUD"), body)
        }
    }

    func testExtraUsageDuplicateKeysRejectWholeReading() {
        let duplicateCases = [
            """
            {
              "five_hour": { "utilization": 25.0, "resets_at": "2026-10-10T02:00:00Z" },
              "extra_usage": {
                "is_enabled": false,
                "is_enabled": true,
                "monthly_limit": 3500,
                "used_credits": 847,
                "currency": "AUD",
                "decimal_places": 2
              }
            }
            """,
            """
            {
              "five_hour": { "utilization": 25.0, "resets_at": "2026-10-10T02:00:00Z" },
              "extra_usage": {
                "is_enabled": true,
                "is_enabled": false,
                "monthly_limit": 3500,
                "used_credits": 847,
                "currency": "AUD",
                "decimal_places": 2
              }
            }
            """,
            """
            {
              "five_hour": { "utilization": 25.0, "resets_at": "2026-10-10T02:00:00Z" },
              "extra_usage": {
                "is_enabled": true,
                "monthly_limit": 3500,
                "used_credits": 847,
                "used_credits": 847,
                "currency": "AUD",
                "decimal_places": 2
              }
            }
            """,
            """
            {
              "five_hour": { "utilization": 25.0, "resets_at": "2026-10-10T02:00:00Z" },
              "extra_usage": {
                "is_enabled": true,
                "monthly_limit": 3500,
                "monthly_limit": 3500,
                "used_credits": 847,
                "currency": "AUD",
                "decimal_places": 2
              }
            }
            """,
            """
            {
              "five_hour": { "utilization": 25.0, "resets_at": "2026-10-10T02:00:00Z" },
              "extra_usage": {
                "is_enabled": true,
                "monthly_limit": 3500,
                "used_credits": 847,
                "currency": "AUD",
                "currency": "AUD",
                "decimal_places": 2
              }
            }
            """,
            """
            {
              "five_hour": { "utilization": 25.0, "resets_at": "2026-10-10T02:00:00Z" },
              "extra_usage": {
                "is_enabled": true,
                "monthly_limit": 3500,
                "used_credits": 847,
                "currency": "AUD",
                "decimal_places": 2,
                "decimal_places": 2
              }
            }
            """,
            """
            {
              "five_hour": { "utilization": 25.0, "resets_at": "2026-10-10T02:00:00Z" },
              "extra_usage": { "is_enabled": false },
              "extra_usage": { "is_enabled": false }
            }
            """,
            """
            {
              "five_hour": { "utilization": 25.0, "resets_at": "2026-10-10T02:00:00Z" },
              "extra_usage": {
                "is_enabled": true,
                "\\u0069s_enabled": false,
                "monthly_limit": 3500,
                "used_credits": 847,
                "currency": "AUD",
                "decimal_places": 2
              }
            }
            """
        ]
        for jsonStr in duplicateCases {
            XCTAssertThrowsError(try ClaudeUsageDecoder.decode(Data(jsonStr.utf8))) { error in
                guard case ReadFailure.invalidPayload(let detail) = error else {
                    return XCTFail("Expected invalidPayload, got \(error)")
                }
                XCTAssertEqual(detail, ClaudeUsageDecoder.duplicateKeyDetail)
            }
        }
    }
}


