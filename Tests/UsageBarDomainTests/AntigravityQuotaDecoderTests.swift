import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders

final class AntigravityQuotaDecoderTests: XCTestCase {
    private var fixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/antigravity-quota-summary.json")
        return try! Data(contentsOf: url)
    }

    /// The 16 Oct 2026 capture, the first payload with the "Gemini 4 Argon" group.
    private var argonFixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/antigravity-quota-summary-argon.json")
        return try! Data(contentsOf: url)
    }

    /// The 25 Nov 2026 capture, the first payload whose untouched buckets have no resetTime.
    private var untouched3pFixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/antigravity-quota-summary-untouched-3p.json")
        return try! Data(contentsOf: url)
    }

    /// Loads the Argon fixture, lets `edit` change `response.groups`, and returns the edited bytes.
    /// In the fixture the groups are Gemini (0), Claude and GPT (1), Argon (2). Argon's only bucket is index 0.
    private func argonPayload(editingGroups edit: (inout [[String: Any]]) -> Void) throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: argonFixtureData) as? [String: Any])
        var response = try XCTUnwrap(root["response"] as? [String: Any])
        var groups = try XCTUnwrap(response["groups"] as? [[String: Any]])
        edit(&groups)
        response["groups"] = groups
        root["response"] = response
        return try JSONSerialization.data(withJSONObject: root)
    }

    // MARK: - Task 1: Happy Path & Core Invariants

    func testDecodesCapturedFixtureWithFourWindowsAcrossTwoPools() throws {
        let reading = try AntigravityQuotaDecoder.decode(fixtureData)

        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(reading.pools.count, 2)

        // Pool verification (unprefixed, provider-local pool identity per specification)
        let geminiPool = try XCTUnwrap(reading.pools.first { $0.pool.rawValue == "gemini" })
        XCTAssertEqual(geminiPool.displayName, "Gemini Models")

        let threePPool = try XCTUnwrap(reading.pools.first { $0.pool.rawValue == "3p" })
        XCTAssertEqual(threePPool.displayName, "Claude and GPT models")

        // Window verification
        let gemini5h = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "antigravity.gemini-5h" })
        XCTAssertEqual(gemini5h.pool.rawValue, "gemini")
        XCTAssertEqual(gemini5h.period, .session)
        XCTAssertEqual(gemini5h.displayLabel, "5h")
        XCTAssertEqual(gemini5h.used.used, (1.0 - 0.9796609) * 100, accuracy: 1e-5)

        let geminiWk = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "antigravity.gemini-weekly" })
        XCTAssertEqual(geminiWk.pool.rawValue, "gemini")
        XCTAssertEqual(geminiWk.period, .weekly)
        XCTAssertEqual(geminiWk.displayLabel, "wk")
        XCTAssertEqual(geminiWk.used.used, 4.01476, accuracy: 1e-5)

        let threeP5h = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "antigravity.3p-5h" })
        XCTAssertEqual(threeP5h.pool.rawValue, "3p")
        XCTAssertEqual(threeP5h.period, .session)
        XCTAssertEqual(threeP5h.displayLabel, "5h")
        XCTAssertEqual(threeP5h.used.used, 0.0)

        let threePWk = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "antigravity.3p-weekly" })
        XCTAssertEqual(threePWk.pool.rawValue, "3p")
        XCTAssertEqual(threePWk.period, .weekly)
        XCTAssertEqual(threePWk.displayLabel, "wk")
        XCTAssertEqual(threePWk.used.used, 0.0)
    }

    // The payload rule: a window at 0% is idle-rolling unless another 0% window in the same payload has a later start
    // (reset minus 5 h or 7 d). In the captured fixture both 3p windows are at 0% and share the start
    // 2026-08-21T00:36:04Z, so both roll. Gemini is in use and keeps its reset.
    func testDetectionRuleAntigravity3pWithZeroUsageIsIdleRollingWindow() throws {
        let reading = try AntigravityQuotaDecoder.decode(fixtureData)
        let threeP5h = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "antigravity.3p-5h" })
        XCTAssertEqual(threeP5h.semantics, .idleRolling)

        let threePWk = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "antigravity.3p-weekly" })
        XCTAssertEqual(threePWk.semantics, .idleRolling)
    }

    func testDetectionRuleAntigravityGeminiWithUsageHasFixedBoundary() throws {
        let reading = try AntigravityQuotaDecoder.decode(fixtureData)
        let gemini5h = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "antigravity.gemini-5h" })
        XCTAssertEqual(gemini5h.semantics, .fixedBoundary)

        let geminiWk = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "antigravity.gemini-weekly" })
        XCTAssertEqual(geminiWk.semantics, .fixedBoundary)
    }

    func testOrientationCalculationIsAsymmetricAndExact() throws {

        // remainingFraction 0.9598524 must decode to exactly (1 - 0.9598524) * 100 = 4.01476% used
        let used = try PercentageConversion.usedFromRemainingFraction(0.9598524)
        XCTAssertEqual(used.used, 4.01476, accuracy: 1e-5)

        // Endpoint and midpoint checks
        XCTAssertEqual(try PercentageConversion.usedFromRemainingFraction(0.0).used, 100.0)
        XCTAssertEqual(try PercentageConversion.usedFromRemainingFraction(1.0).used, 0.0)
        XCTAssertEqual(try PercentageConversion.usedFromRemainingFraction(0.25).used, 75.0)
        XCTAssertEqual(try PercentageConversion.usedFromRemainingFraction(0.75).used, 25.0)
    }

    func testAcceptsIntegerAndDoubleRemainingFractionsAndRejectsBoolean() throws {
        let jsonWithIntAndDouble = makeValidPayload(
            gemini5hRemaining: "0.9598524",
            geminiWkRemaining: "0.5",
            threeP5hRemaining: "1",
            threePWkRemaining: "0"
        )
        let reading = try AntigravityQuotaDecoder.decode(jsonWithIntAndDouble)
        XCTAssertEqual(reading.windows.count, 4)

        // Boolean true and false must be rejected
        let jsonWithBoolTrue = makeValidPayload(gemini5hRemaining: "true")
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(jsonWithBoolTrue)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for boolean true, got \(error)")
                return
            }
        }

        let jsonWithBoolFalse = makeValidPayload(gemini5hRemaining: "false")
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(jsonWithBoolFalse)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for boolean false, got \(error)")
                return
            }
        }
    }

    func testParsesTimestampGrammarWithWholeSecondZFractionalAndOffset() throws {
        // Whole second Z
        let wholeSecond = "2026-08-25T00:42:22Z"
        let parsedWhole = try XCTUnwrap(try? ProviderTimestamp.parse(wholeSecond))

        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: parsedWhole)
        XCTAssertEqual(components.year, 2026)
        XCTAssertEqual(components.month, 8)
        XCTAssertEqual(components.day, 25)
        XCTAssertEqual(components.hour, 0)
        XCTAssertEqual(components.minute, 42)
        XCTAssertEqual(components.second, 22)

        // Fractional seconds Z
        let fractionalPayload = makeValidPayload(gemini5hReset: "\"2026-08-21T05:29:20.123Z\"")
        let readingFractional = try AntigravityQuotaDecoder.decode(fractionalPayload)
        XCTAssertEqual(readingFractional.windows.count, 4)

        // Offset format
        let offsetPayload = makeValidPayload(gemini5hReset: "\"2026-08-21T05:29:20.771911+00:00\"")
        let readingOffset = try AntigravityQuotaDecoder.decode(offsetPayload)
        XCTAssertEqual(readingOffset.windows.count, 4)
    }

    func testDecodesWhenOptionalBucketDescriptionIsOmittedOrNull() throws {
        // Omitted description
        let jsonWithoutDescriptions = makeValidPayload()
        let readingOmitted = try AntigravityQuotaDecoder.decode(jsonWithoutDescriptions)
        XCTAssertEqual(readingOmitted.windows.count, 4)

        // Explicit null description (tolerated in optional descriptive field)
        let jsonWithNullDescription = """
        {
            "response": {
                "groups": [
                    {
                        "displayName": "Gemini Models",
                        "buckets": [
                            {
                                "bucketId": "gemini-5h",
                                "displayName": "5h",
                                "description": null,
                                "window": "5h",
                                "remainingFraction": 1,
                                "resetTime": "2026-08-21T05:29:20Z"
                            },
                            {
                                "bucketId": "gemini-weekly",
                                "displayName": "Wk",
                                "window": "weekly",
                                "remainingFraction": 1,
                                "resetTime": "2026-08-25T00:42:22Z"
                            }
                        ]
                    },
                    {
                        "displayName": "Claude and GPT models",
                        "buckets": [
                            {
                                "bucketId": "3p-5h",
                                "displayName": "5h",
                                "window": "5h",
                                "remainingFraction": 1,
                                "resetTime": "2026-08-21T05:36:04Z"
                            },
                            {
                                "bucketId": "3p-weekly",
                                "displayName": "Wk",
                                "window": "weekly",
                                "remainingFraction": 1,
                                "resetTime": "2026-08-28T00:36:04Z"
                            }
                        ]
                    }
                ]
            }
        }
        """.data(using: .utf8)!
        let readingNull = try AntigravityQuotaDecoder.decode(jsonWithNullDescription)
        XCTAssertEqual(readingNull.windows.count, 4)
    }

    func testDeduplicatesQuotaPoolInfoAcrossSplitGroupsWithSameDisplayName() throws {
        let splitGroups = """
        {
            "response": {
                "groups": [
                    {
                        "displayName": "Gemini Models",
                        "buckets": [
                            {"bucketId": "gemini-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:29:20Z"}
                        ]
                    },
                    {
                        "displayName": "Gemini Models",
                        "buckets": [
                            {"bucketId": "gemini-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-25T00:42:22Z"}
                        ]
                    },
                    {
                        "displayName": "Claude and GPT models",
                        "buckets": [
                            {"bucketId": "3p-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:36:04Z"},
                            {"bucketId": "3p-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-28T00:36:04Z"}
                        ]
                    }
                ]
            }
        }
        """.data(using: .utf8)!

        let reading = try AntigravityQuotaDecoder.decode(splitGroups)
        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(reading.pools.count, 2)
        XCTAssertEqual(reading.pools.map { $0.pool.rawValue }, ["gemini", "3p"])
    }

    // MARK: - Task 2: Contract Enforcement, Validation & Error Taxonomy

    func testRejectsPayloadWhenEachOfFourBucketsIsMissingInTurn() {
        let buckets = ["gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"]

        for omittedBucket in buckets {
            let json = makePayloadOmitting(bucketId: omittedBucket)
            XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(json), "Expected failure when omitting \(omittedBucket)") { error in
                guard case ReadFailure.invalidPayload = error else {
                    XCTFail("Expected invalidPayload when omitting \(omittedBucket), got \(error)")
                    return
                }
            }
        }
    }

    func testRejectsPayloadWithExtraUnexpectedBucketReachingFinalSetGate() {
        // A syntactically valid 5th bucket (extra-5h) passes identity parsing and fails the exact-four set gate
        let extraBucket = """
        {
            "response": {
                "groups": [
                    {
                        "displayName": "Gemini Models",
                        "buckets": [
                            {"bucketId": "gemini-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:29:20Z"},
                            {"bucketId": "gemini-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-25T00:42:22Z"},
                            {"bucketId": "extra-5h", "displayName": "Extra 5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:29:20Z"}
                        ]
                    },
                    {
                        "displayName": "Claude and GPT models",
                        "buckets": [
                            {"bucketId": "3p-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:36:04Z"},
                            {"bucketId": "3p-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-28T00:36:04Z"}
                        ]
                    }
                ]
            }
        }
        """.data(using: .utf8)!

        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(extraBucket)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for extra bucket reaching set gate, got \(error)")
                return
            }
        }
    }

    func testRejectsDuplicateBucketIdAcrossGroupsOrWithinGroup() {
        let duplicateBucket = """
        {
            "response": {
                "groups": [
                    {
                        "displayName": "Gemini Models",
                        "buckets": [
                            {"bucketId": "gemini-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:29:20Z"},
                            {"bucketId": "gemini-5h", "displayName": "5h duplicate", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:29:20Z"},
                            {"bucketId": "gemini-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-25T00:42:22Z"}
                        ]
                    },
                    {
                        "displayName": "Claude and GPT models",
                        "buckets": [
                            {"bucketId": "3p-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:36:04Z"},
                            {"bucketId": "3p-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-28T00:36:04Z"}
                        ]
                    }
                ]
            }
        }
        """.data(using: .utf8)!

        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(duplicateBucket)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for duplicate bucketId, got \(error)")
                return
            }
        }
    }

    func testRejectsConflictingGroupDisplayNameForSamePool() {
        let conflictingGroupDisplayName = """
        {
            "response": {
                "groups": [
                    {
                        "displayName": "Gemini Models First",
                        "buckets": [
                            {"bucketId": "gemini-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:29:20Z"}
                        ]
                    },
                    {
                        "displayName": "Gemini Models Second",
                        "buckets": [
                            {"bucketId": "gemini-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-25T00:42:22Z"}
                        ]
                    },
                    {
                        "displayName": "Claude and GPT models",
                        "buckets": [
                            {"bucketId": "3p-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:36:04Z"},
                            {"bucketId": "3p-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-28T00:36:04Z"}
                        ]
                    }
                ]
            }
        }
        """.data(using: .utf8)!

        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(conflictingGroupDisplayName)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for conflicting group displayName, got \(error)")
                return
            }
        }
    }

    func testUnrecognisedWindowValueThrowsUnsupportedPayload() {
        let unknownWindow = """
        {
            "response": {
                "groups": [
                    {
                        "displayName": "Gemini Models",
                        "buckets": [
                            {"bucketId": "gemini-daily", "displayName": "Daily", "window": "daily", "remainingFraction": 1, "resetTime": "2026-08-21T05:29:20Z"},
                            {"bucketId": "gemini-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-25T00:42:22Z"}
                        ]
                    },
                    {
                        "displayName": "Claude and GPT models",
                        "buckets": [
                            {"bucketId": "3p-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:36:04Z"},
                            {"bucketId": "3p-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-28T00:36:04Z"}
                        ]
                    }
                ]
            }
        }
        """.data(using: .utf8)!

        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(unknownWindow)) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected unsupportedPayload for unrecognised window 'daily', got \(error)")
                return
            }
        }
    }

    func testRejectsBucketIdSuffixMismatchWithWindow() {
        let mismatch = """
        {
            "response": {
                "groups": [
                    {
                        "displayName": "Gemini Models",
                        "buckets": [
                            {"bucketId": "gemini-5h", "displayName": "Weekly", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-25T00:42:22Z"},
                            {"bucketId": "gemini-weekly", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:29:20Z"}
                        ]
                    },
                    {
                        "displayName": "Claude and GPT models",
                        "buckets": [
                            {"bucketId": "3p-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:36:04Z"},
                            {"bucketId": "3p-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-28T00:36:04Z"}
                        ]
                    }
                ]
            }
        }
        """.data(using: .utf8)!

        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(mismatch)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload, got \(error)")
                return
            }
        }
    }

    func testRejectsPoolRemainderFailingSlugValidation() {
        // Empty pool slug remainder
        let emptySlug = """
        {
            "response": {
                "groups": [
                    {
                        "displayName": "Gemini Models",
                        "buckets": [
                            {"bucketId": "-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:29:20Z"},
                            {"bucketId": "gemini-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-25T00:42:22Z"}
                        ]
                    },
                    {
                        "displayName": "Claude and GPT models",
                        "buckets": [
                            {"bucketId": "3p-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:36:04Z"},
                            {"bucketId": "3p-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-28T00:36:04Z"}
                        ]
                    }
                ]
            }
        }
        """.data(using: .utf8)!

        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(emptySlug)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for empty pool slug, got \(error)")
                return
            }
        }

        // Non-empty pool slug with illegal character '@'
        let illegalCharSlug = """
        {
            "response": {
                "groups": [
                    {
                        "displayName": "Gemini Models",
                        "buckets": [
                            {"bucketId": "gemini@pool-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:29:20Z"},
                            {"bucketId": "gemini-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-25T00:42:22Z"}
                        ]
                    },
                    {
                        "displayName": "Claude and GPT models",
                        "buckets": [
                            {"bucketId": "3p-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:36:04Z"},
                            {"bucketId": "3p-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-28T00:36:04Z"}
                        ]
                    }
                ]
            }
        }
        """.data(using: .utf8)!

        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(illegalCharSlug)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for illegal character in pool slug, got \(error)")
                return
            }
        }
    }

    // gemini-5h is in use here (`makeValidPayload` defaults it to 0.9796609). An absent resetTime is accepted only at
    // exactly 1, so the missing case below must keep a used bucket to stay a rejection.
    func testRejectsMissingNullAndMalformedResetTime() {
        let missingReset = makeValidPayload(gemini5hReset: nil)
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(missingReset)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for missing resetTime, got \(error)")
                return
            }
        }

        let nullReset = makeValidPayload(gemini5hReset: "null")
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(nullReset)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for null resetTime, got \(error)")
                return
            }
        }

        let malformedReset = makeValidPayload(gemini5hReset: "\"not-a-date\"")
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(malformedReset)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for malformed resetTime, got \(error)")
                return
            }
        }
    }

    func testRejectsOutOfRangeAndNonFiniteRemainingFraction() {
        let negative = makeValidPayload(gemini5hRemaining: "-0.01")
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(negative)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for negative remainingFraction, got \(error)")
                return
            }
        }

        let overOne = makeValidPayload(gemini5hRemaining: "1.0001")
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(overOne)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for remainingFraction > 1, got \(error)")
                return
            }
        }

        let nanString = makeValidPayload(gemini5hRemaining: "\"NaN\"")
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(nanString)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for NaN string remainingFraction, got \(error)")
                return
            }
        }

        // -1e400 parses via JSONSerialization into NSNumber with doubleValue = -infinity
        let infinitePayload = makeValidPayload(gemini5hRemaining: "-1e400")
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(infinitePayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for -infinity remainingFraction, got \(error)")
                return
            }
        }
    }

    // Policy note: Null handling at required structural levels is inferred policy, not observed,
    // because the captured wire format contains no nulls.
    func testRejectsNullAtEachRequiredLevel() {
        let nullRoot = "null".data(using: .utf8)!
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(nullRoot)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for null root, got \(error)")
                return
            }
        }

        let nullResponse = "{\"response\": null}".data(using: .utf8)!
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(nullResponse)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for null response, got \(error)")
                return
            }
        }

        let nullGroups = "{\"response\": {\"groups\": null}}".data(using: .utf8)!
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(nullGroups)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for null groups, got \(error)")
                return
            }
        }

        let nullGroupItem = "{\"response\": {\"groups\": [null]}}".data(using: .utf8)!
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(nullGroupItem)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for null group item, got \(error)")
                return
            }
        }

        let nullGroupDisplayName = """
        {
            "response": {
                "groups": [
                    {
                        "displayName": null,
                        "buckets": [
                            {"bucketId": "gemini-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:29:20Z"},
                            {"bucketId": "gemini-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-25T00:42:22Z"}
                        ]
                    },
                    {
                        "displayName": "Claude and GPT models",
                        "buckets": [
                            {"bucketId": "3p-5h", "displayName": "5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-08-21T05:36:04Z"},
                            {"bucketId": "3p-weekly", "displayName": "Wk", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-08-28T00:36:04Z"}
                        ]
                    }
                ]
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(nullGroupDisplayName)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for null group displayName, got \(error)")
                return
            }
        }

        let nullBuckets = """
        {
            "response": {
                "groups": [
                    {"displayName": "Gemini", "buckets": null}
                ]
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(nullBuckets)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for null buckets, got \(error)")
                return
            }
        }

        let nullBucketItem = """
        {
            "response": {
                "groups": [
                    {"displayName": "Gemini", "buckets": [null]}
                ]
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(nullBucketItem)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for null bucket item, got \(error)")
                return
            }
        }

        let nullBucketId = makeValidPayload(gemini5hBucketId: "null")
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(nullBucketId)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for null bucketId, got \(error)")
                return
            }
        }

        let nullWindow = makeValidPayload(gemini5hWindow: "null")
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(nullWindow)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for null window, got \(error)")
                return
            }
        }

        let nullRemaining = makeValidPayload(gemini5hRemaining: "null")
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(nullRemaining)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for null remainingFraction, got \(error)")
                return
            }
        }
    }

    func testRejectsWrongTypesAtRootAndContainerLevels() {
        // String and array root
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode("\"string\"".data(using: .utf8)!)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for string root, got \(error)")
                return
            }
        }
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode("[]".data(using: .utf8)!)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for array root, got \(error)")
                return
            }
        }
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode("123".data(using: .utf8)!)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for number root, got \(error)")
                return
            }
        }
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode("true".data(using: .utf8)!)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for bool root, got \(error)")
                return
            }
        }

        // Response as string, number, bool, array
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode("{\"response\": \"bad\"}".data(using: .utf8)!)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for string response, got \(error)")
                return
            }
        }
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode("{\"response\": 123}".data(using: .utf8)!)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for number response, got \(error)")
                return
            }
        }
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode("{\"response\": true}".data(using: .utf8)!)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for bool response, got \(error)")
                return
            }
        }

        // Groups as object, string, number, bool
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode("{\"response\": {\"groups\": {}}}".data(using: .utf8)!)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for object groups, got \(error)")
                return
            }
        }
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode("{\"response\": {\"groups\": 123}}".data(using: .utf8)!)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for number groups, got \(error)")
                return
            }
        }
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode("{\"response\": {\"groups\": [\"not-a-dict\"]}}".data(using: .utf8)!)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for string item in groups array, got \(error)")
                return
            }
        }

        // Buckets as string, number, bool, non-dict item
        let bucketsAsString = "{\"response\": {\"groups\": [{\"displayName\": \"Gemini\", \"buckets\": \"not-an-array\"}]}}".data(using: .utf8)!
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(bucketsAsString)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for string buckets, got \(error)")
                return
            }
        }
        let bucketsAsNumber = "{\"response\": {\"groups\": [{\"displayName\": \"Gemini\", \"buckets\": 123}]}}".data(using: .utf8)!
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(bucketsAsNumber)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for number buckets, got \(error)")
                return
            }
        }
        let bucketsWithNonDictItem = "{\"response\": {\"groups\": [{\"displayName\": \"Gemini\", \"buckets\": [123]}]}}".data(using: .utf8)!
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(bucketsWithNonDictItem)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for number item in buckets array, got \(error)")
                return
            }
        }
    }

    func testRejectsEmptyGroupsAndEmptyBuckets() {
        let emptyGroups = "{\"response\": {\"groups\": []}}".data(using: .utf8)!
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(emptyGroups)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for empty groups, got \(error)")
                return
            }
        }

        let emptyBuckets = """
        {
            "response": {
                "groups": [
                    {"displayName": "Gemini", "buckets": []}
                ]
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(emptyBuckets)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for empty buckets, got \(error)")
                return
            }
        }
    }

    func testIgnoresUnknownExtraFields() throws {
        let jsonWithExtras = """
        {
            "unrelatedRoot": "extra",
            "response": {
                "unrelatedResponse": 123,
                "groups": [
                    {
                        "displayName": "Gemini Models",
                        "extraGroup": true,
                        "buckets": [
                            {
                                "bucketId": "gemini-5h",
                                "displayName": "Five Hour Limit Remaining",
                                "window": "5h",
                                "remainingFraction": 0.9796609,
                                "resetTime": "2026-08-21T05:29:20Z",
                                "extraField": "ignored"
                            },
                            {
                                "bucketId": "gemini-weekly",
                                "displayName": "Weekly Limit Remaining",
                                "window": "weekly",
                                "remainingFraction": 0.9598524,
                                "resetTime": "2026-08-25T00:42:22Z"
                            }
                        ]
                    },
                    {
                        "displayName": "Claude and GPT models",
                        "buckets": [
                            {
                                "bucketId": "3p-5h",
                                "displayName": "Five Hour Limit Remaining",
                                "window": "5h",
                                "remainingFraction": 1,
                                "resetTime": "2026-08-21T05:36:04Z"
                            },
                            {
                                "bucketId": "3p-weekly",
                                "displayName": "Weekly Limit Remaining",
                                "window": "weekly",
                                "remainingFraction": 1,
                                "resetTime": "2026-08-28T00:36:04Z"
                            }
                        ]
                    }
                ]
            }
        }
        """.data(using: .utf8)!

        let reading = try AntigravityQuotaDecoder.decode(jsonWithExtras)
        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(reading.pools.count, 2)
    }

    // MARK: - Helpers

    private func makeValidPayload(
        gemini5hBucketId: String = "\"gemini-5h\"",
        gemini5hWindow: String = "\"5h\"",
        gemini5hRemaining: String = "0.9796609",
        gemini5hReset: String? = "\"2026-08-21T05:29:20Z\"",
        geminiWkRemaining: String = "0.9598524",
        geminiWkReset: String? = "\"2026-08-25T00:42:22Z\"",
        threeP5hRemaining: String = "1",
        threeP5hReset: String? = "\"2026-08-21T05:36:04Z\"",
        threePWkRemaining: String = "1",
        threePWkReset: String? = "\"2026-08-28T00:36:04Z\""
    ) -> Data {
        // Each reset is a JSON literal, quotes included, so a test can pass `null` or `123`. nil leaves the key out.
        func resetPart(_ reset: String?) -> String { reset.map { ", \"resetTime\": \($0)" } ?? "" }
        let json = """
        {
            "response": {
                "groups": [
                    {
                        "displayName": "Gemini Models",
                        "buckets": [
                            {
                                "bucketId": \(gemini5hBucketId),
                                "displayName": "Five Hour Limit Remaining",
                                "window": \(gemini5hWindow),
                                "remainingFraction": \(gemini5hRemaining)
                                \(resetPart(gemini5hReset))
                            },
                            {
                                "bucketId": "gemini-weekly",
                                "displayName": "Weekly Limit Remaining",
                                "window": "weekly",
                                "remainingFraction": \(geminiWkRemaining)
                                \(resetPart(geminiWkReset))
                            }
                        ]
                    },
                    {
                        "displayName": "Claude and GPT models",
                        "buckets": [
                            {
                                "bucketId": "3p-5h",
                                "displayName": "Five Hour Limit Remaining",
                                "window": "5h",
                                "remainingFraction": \(threeP5hRemaining)
                                \(resetPart(threeP5hReset))
                            },
                            {
                                "bucketId": "3p-weekly",
                                "displayName": "Weekly Limit Remaining",
                                "window": "weekly",
                                "remainingFraction": \(threePWkRemaining)
                                \(resetPart(threePWkReset))
                            }
                        ]
                    }
                ]
            }
        }
        """
        return json.data(using: .utf8)!
    }

    private func makePayloadOmitting(bucketId: String) -> Data {
        var groups: [String] = []

        var geminiBuckets: [String] = []
        if bucketId != "gemini-5h" {
            geminiBuckets.append("{\"bucketId\": \"gemini-5h\", \"displayName\": \"5h\", \"window\": \"5h\", \"remainingFraction\": 1, \"resetTime\": \"2026-08-21T05:29:20Z\"}")
        }
        if bucketId != "gemini-weekly" {
            geminiBuckets.append("{\"bucketId\": \"gemini-weekly\", \"displayName\": \"Wk\", \"window\": \"weekly\", \"remainingFraction\": 1, \"resetTime\": \"2026-08-25T00:42:22Z\"}")
        }
        if !geminiBuckets.isEmpty {
            groups.append("{\"displayName\": \"Gemini Models\", \"buckets\": [\(geminiBuckets.joined(separator: ", "))]}")
        }

        var threePBuckets: [String] = []
        if bucketId != "3p-5h" {
            threePBuckets.append("{\"bucketId\": \"3p-5h\", \"displayName\": \"5h\", \"window\": \"5h\", \"remainingFraction\": 1, \"resetTime\": \"2026-08-21T05:36:04Z\"}")
        }
        if bucketId != "3p-weekly" {
            threePBuckets.append("{\"bucketId\": \"3p-weekly\", \"displayName\": \"Wk\", \"window\": \"weekly\", \"remainingFraction\": 1, \"resetTime\": \"2026-08-28T00:36:04Z\"}")
        }
        if !threePBuckets.isEmpty {
            groups.append("{\"displayName\": \"Claude and GPT models\", \"buckets\": [\(threePBuckets.joined(separator: ", "))]}")
        }

        let json = "{\"response\": {\"groups\": [\(groups.joined(separator: ", "))]}}"
        return json.data(using: .utf8)!
    }

    /// One bucket for `idleRulePayload`. Each test writes `resetTime` by hand, so the test does no window-length
    /// arithmetic of its own. A start is the reset minus 5 h or 7 d. The plan's T1 table gives the start of every
    /// bucket (`docs/superpowers/plans/2026-10-16-antigravity-payload-idle-rule.md`).
    private struct IdleRuleBucket {
        let remainingFraction: Double
        /// nil leaves the key out, as Antigravity does for an untouched bucket since 24 Nov 2026.
        let resetTime: String?
    }

    /// The four base buckets, Gemini group first, with the given values.
    private func idleRulePayload(
        gemini5h: IdleRuleBucket,
        geminiWeekly: IdleRuleBucket,
        threeP5h: IdleRuleBucket,
        threePWeekly: IdleRuleBucket
    ) throws -> Data {
        func bucket(_ id: String, _ window: String, _ values: IdleRuleBucket) -> [String: Any] {
            var bucket: [String: Any] = ["bucketId": id, "window": window, "remainingFraction": values.remainingFraction]
            bucket["resetTime"] = values.resetTime
            return bucket
        }
        let groups: [[String: Any]] = [
            ["displayName": "Gemini Models", "buckets": [bucket("gemini-5h", "5h", gemini5h), bucket("gemini-weekly", "weekly", geminiWeekly)]],
            ["displayName": "Claude and GPT models", "buckets": [bucket("3p-5h", "5h", threeP5h), bucket("3p-weekly", "weekly", threePWeekly)]],
        ]
        return try JSONSerialization.data(withJSONObject: ["response": ["groups": groups]])
    }

    private func windowNamed(_ id: String, in reading: ProviderReading) throws -> UsageWindow {
        try XCTUnwrap(reading.windows.first { $0.id.rawValue == "antigravity.\(id)" })
    }

    // MARK: - Payload idle rule

    // A reconstruction, not a captured payload. No raw payload of a chained window has been captured,
    // and the history keeps decoded snapshots only. The values come from the history row read at 2026-10-11T22:51:44.282Z
    // (`scratch/antigravity-idle-rule-2026-10-16/plan/chained-3p-weekly-rows.jsonl`). `remainingFraction` is 1 − used/100.
    func testPayloadRuleKeepsChained3pWeeklyAndRollsUnusedGeminiFromHistory() throws {
        let data = try idleRulePayload(
            gemini5h: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-12T03:51:44Z"),
            geminiWeekly: IdleRuleBucket(remainingFraction: 0.5967317, resetTime: "2026-10-14T02:45:23Z"),
            threeP5h: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-12T03:51:44Z"),
            threePWeekly: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-18T13:50:00Z")
        )
        let reading = try AntigravityQuotaDecoder.decode(data)

        let threePWeekly = try windowNamed("3p-weekly", in: reading)
        XCTAssertEqual(threePWeekly.semantics, .fixedBoundary, "3p weekly is chained to its 11 Oct boundary, so it keeps its reset")
        XCTAssertEqual(threePWeekly.resetsAt, try ProviderTimestamp.parse("2026-10-18T13:50:00Z"))
        XCTAssertEqual(try windowNamed("gemini-5h", in: reading).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("3p-5h", in: reading).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("gemini-weekly", in: reading).semantics, .fixedBoundary)
    }

    // A reconstruction, not a captured payload. No raw payload of a chained window has been captured,
    // and the history keeps decoded snapshots only. The values come from the history row read at 2026-09-23T05:08:10.865Z
    // (`scratch/antigravity-idle-rule-2026-10-16/plan/chained-gemini-5h-rows.jsonl`). `remainingFraction` is 1 − used/100.
    func testPayloadRuleKeepsChainedGeminiBesideRolling3pFromHistory() throws {
        let data = try idleRulePayload(
            gemini5h: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-09-23T10:05:18Z"),
            geminiWeekly: IdleRuleBucket(remainingFraction: 0.9162022, resetTime: "2026-09-30T02:45:23Z"),
            threeP5h: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-09-23T10:08:03Z"),
            threePWeekly: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-09-30T05:08:03Z")
        )
        let reading = try AntigravityQuotaDecoder.decode(data)

        let gemini5h = try windowNamed("gemini-5h", in: reading)
        XCTAssertEqual(gemini5h.semantics, .fixedBoundary, "Gemini 5h starts 05:05:18Z, before the 05:08:03Z start of the 3p windows")
        XCTAssertEqual(gemini5h.resetsAt, try ProviderTimestamp.parse("2026-09-23T10:05:18Z"))
        XCTAssertEqual(try windowNamed("3p-5h", in: reading).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("3p-weekly", in: reading).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("gemini-weekly", in: reading).semantics, .fixedBoundary)
    }

    func testPayloadRuleRollsASingleUnusedWindow() throws {
        // A lone chained window would read the same and is also called rolling. That is the open case, left open by
        // Mark on 16 Oct 2026.
        let data = try idleRulePayload(
            gemini5h: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-16T05:44:36Z"),
            geminiWeekly: IdleRuleBucket(remainingFraction: 0.9, resetTime: "2026-10-21T02:45:23Z"),
            threeP5h: IdleRuleBucket(remainingFraction: 0.8, resetTime: "2026-10-16T04:10:00Z"),
            threePWeekly: IdleRuleBucket(remainingFraction: 0.6, resetTime: "2026-10-20T09:00:00Z")
        )
        let reading = try AntigravityQuotaDecoder.decode(data)

        XCTAssertEqual(try windowNamed("gemini-5h", in: reading).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("gemini-weekly", in: reading).semantics, .fixedBoundary)
        XCTAssertEqual(try windowNamed("3p-5h", in: reading).semantics, .fixedBoundary)
        XCTAssertEqual(try windowNamed("3p-weekly", in: reading).semantics, .fixedBoundary)
    }

    func testPayloadRuleRollsFiveHourAndWeeklyWindowsSharingAStart() throws {
        let data = try idleRulePayload(
            gemini5h: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-16T05:44:36Z"),
            geminiWeekly: IdleRuleBucket(remainingFraction: 0.9, resetTime: "2026-10-21T02:45:23Z"),
            threeP5h: IdleRuleBucket(remainingFraction: 0.8, resetTime: "2026-10-16T04:10:00Z"),
            threePWeekly: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-23T00:44:36Z")
        )
        let reading = try AntigravityQuotaDecoder.decode(data)

        XCTAssertEqual(try windowNamed("gemini-5h", in: reading).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("3p-weekly", in: reading).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("gemini-weekly", in: reading).semantics, .fixedBoundary)
        XCTAssertEqual(try windowNamed("3p-5h", in: reading).semantics, .fixedBoundary)
    }

    func testPayloadRuleKeepsAUsedWindowFixedEvenWithTheLatestStart() throws {
        let data = try idleRulePayload(
            gemini5h: IdleRuleBucket(remainingFraction: 0.9, resetTime: "2026-10-16T04:10:00Z"),
            geminiWeekly: IdleRuleBucket(remainingFraction: 0.9, resetTime: "2026-10-21T02:45:23Z"),
            threeP5h: IdleRuleBucket(remainingFraction: 0.85, resetTime: "2026-10-16T05:44:36Z"),
            threePWeekly: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-23T00:44:36Z")
        )
        let reading = try AntigravityQuotaDecoder.decode(data)

        XCTAssertEqual(try windowNamed("3p-5h", in: reading).semantics, .fixedBoundary)
        XCTAssertEqual(try windowNamed("3p-weekly", in: reading).semantics, .idleRolling)
    }

    func testPayloadRuleIgnoresUsedWindowsWhenFindingTheLatestStart() throws {
        let data = try idleRulePayload(
            gemini5h: IdleRuleBucket(remainingFraction: 0.8, resetTime: "2026-10-16T05:54:36Z"),
            geminiWeekly: IdleRuleBucket(remainingFraction: 0.9, resetTime: "2026-10-21T02:45:23Z"),
            threeP5h: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-16T05:44:36Z"),
            threePWeekly: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-23T00:44:36Z")
        )
        let reading = try AntigravityQuotaDecoder.decode(data)

        XCTAssertEqual(try windowNamed("3p-5h", in: reading).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("3p-weekly", in: reading).semantics, .idleRolling)
    }

    func testArgonFixtureRollsEveryUnusedWindow() throws {
        let reading = try AntigravityQuotaDecoder.decode(argonFixtureData)

        XCTAssertEqual(try windowNamed("gemini-5h", in: reading).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("3p-5h", in: reading).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("3p-weekly", in: reading).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("gemini-argon-wtu-weekly", in: reading).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("gemini-weekly", in: reading).semantics, .fixedBoundary)
    }

    func testPayloadRuleCountsAOneSecondEarlierStartAsChained() throws {
        let data = try idleRulePayload(
            gemini5h: IdleRuleBucket(remainingFraction: 0.9, resetTime: "2026-10-16T04:10:00Z"),
            geminiWeekly: IdleRuleBucket(remainingFraction: 0.9, resetTime: "2026-10-21T02:45:23Z"),
            threeP5h: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-16T05:44:35Z"),
            threePWeekly: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-23T00:44:36Z")
        )
        let reading = try AntigravityQuotaDecoder.decode(data)

        XCTAssertEqual(try windowNamed("3p-5h", in: reading).semantics, .fixedBoundary)
        XCTAssertEqual(try windowNamed("3p-weekly", in: reading).semantics, .idleRolling)
    }

    func testPayloadRuleTreatsEqualMillisecondStartsAsEqual() throws {
        let data = try idleRulePayload(
            gemini5h: IdleRuleBucket(remainingFraction: 0.9, resetTime: "2026-10-16T04:10:00Z"),
            geminiWeekly: IdleRuleBucket(remainingFraction: 0.9, resetTime: "2026-10-21T02:45:23Z"),
            threeP5h: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-16T05:44:36.123Z"),
            threePWeekly: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-23T00:44:36.123Z")
        )
        let reading = try AntigravityQuotaDecoder.decode(data)

        XCTAssertEqual(try windowNamed("3p-5h", in: reading).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("3p-weekly", in: reading).semantics, .idleRolling)
    }

    // For replies with 5h windows. A lone unused weekly window in a weekly-only reply does keep `.unknown` (T6 below).
    func testDecodedWindowsNeverKeepUnknownSemantics() throws {
        let aPayload = try idleRulePayload(
            gemini5h: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-12T03:51:44Z"),
            geminiWeekly: IdleRuleBucket(remainingFraction: 0.5967317, resetTime: "2026-10-14T02:45:23Z"),
            threeP5h: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-12T03:51:44Z"),
            threePWeekly: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-18T13:50:00Z")
        )
        let cPayload = try idleRulePayload(
            gemini5h: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-16T05:44:36Z"),
            geminiWeekly: IdleRuleBucket(remainingFraction: 0.9, resetTime: "2026-10-21T02:45:23Z"),
            threeP5h: IdleRuleBucket(remainingFraction: 0.8, resetTime: "2026-10-16T04:10:00Z"),
            threePWeekly: IdleRuleBucket(remainingFraction: 0.6, resetTime: "2026-10-20T09:00:00Z")
        )
        for (name, payload) in [("base fixture", fixtureData), ("Argon fixture", argonFixtureData), ("payload A", aPayload), ("payload C", cPayload)] {
            let reading = try AntigravityQuotaDecoder.decode(payload)
            for window in reading.windows {
                XCTAssertNotEqual(window.semantics, .unknown, "\(name): \(window.id.rawValue) kept .unknown semantics")
            }
        }
    }

    func testPayloadRuleKeepsAChainedArgonWindowFixed() throws {
        // The payload is synthetic: no chained Argon read has been seen, because Argon first appeared on 16 Oct 2026.
        // The Argon weekly reset below gives it the start 2026-10-15T10:00:00Z, earlier than the 2026-10-15T22:54:36Z
        // start of the other three windows at 0%.
        let data = try argonPayload { groups in
            var buckets = groups[2]["buckets"] as! [[String: Any]]
            buckets[0]["resetTime"] = "2026-10-22T10:00:00Z"
            groups[2]["buckets"] = buckets
        }
        let reading = try AntigravityQuotaDecoder.decode(data)

        let argon = try windowNamed("gemini-argon-wtu-weekly", in: reading)
        XCTAssertEqual(argon.semantics, .fixedBoundary)
        XCTAssertEqual(argon.resetsAt, try ProviderTimestamp.parse("2026-10-22T10:00:00Z"))
        XCTAssertEqual(try windowNamed("gemini-5h", in: reading).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("3p-5h", in: reading).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("3p-weekly", in: reading).semantics, .idleRolling)
    }

    // MARK: - Gemini 4 Argon group (first seen 2026-10-15T22:49:02Z)

    func testDecodesCapturedArgonFixtureWithFiveWindowsAcrossThreePools() throws {
        let reading = try AntigravityQuotaDecoder.decode(argonFixtureData)

        XCTAssertEqual(reading.windows.count, 5)
        XCTAssertEqual(reading.pools.map { $0.pool.rawValue }, ["gemini", "3p", "gemini-argon-wtu"])
        XCTAssertEqual(reading.pools.last?.displayName, "Gemini 4 Argon")

        let argon = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "antigravity.gemini-argon-wtu-weekly" })
        XCTAssertEqual(argon.pool.rawValue, "gemini-argon-wtu")
        XCTAssertEqual(argon.period, .weekly)
        XCTAssertEqual(argon.displayLabel, "wk")
        XCTAssertEqual(argon.used.used, 0.0)
        XCTAssertEqual(argon.resetsAt, try ProviderTimestamp.parse("2026-10-22T22:54:36Z"))

        // The other four windows keep their identity and pool.
        let poolByWindowID = Dictionary(uniqueKeysWithValues: reading.windows.map { ($0.id.rawValue, $0.pool.rawValue) })
        XCTAssertEqual(poolByWindowID["antigravity.gemini-5h"], "gemini")
        XCTAssertEqual(poolByWindowID["antigravity.gemini-weekly"], "gemini")
        XCTAssertEqual(poolByWindowID["antigravity.3p-5h"], "3p")
        XCTAssertEqual(poolByWindowID["antigravity.3p-weekly"], "3p")

        let geminiWk = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "antigravity.gemini-weekly" })
        XCTAssertEqual(geminiWk.used.used, (1.0 - 0.9142792) * 100, accuracy: 1e-5)
    }

    func testArgonWindowAtZeroUsageDecodesWithIdleRollingSemantics() throws {
        let reading = try AntigravityQuotaDecoder.decode(argonFixtureData)
        let argon = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "antigravity.gemini-argon-wtu-weekly" })
        XCTAssertEqual(argon.used.used, 0.0)
        XCTAssertEqual(argon.semantics, .idleRolling, "Argon at 0% usage must decode as .idleRolling")
    }

    func testArgonWindowAtNonZeroUsageDecodesWithFixedBoundarySemantics() throws {
        let data = try argonPayload { groups in
            var buckets = groups[2]["buckets"] as! [[String: Any]]
            buckets[0]["remainingFraction"] = Double(0.62)
            groups[2]["buckets"] = buckets
        }
        let reading = try AntigravityQuotaDecoder.decode(data)
        let argon = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "antigravity.gemini-argon-wtu-weekly" })
        XCTAssertGreaterThan(argon.used.used, 0.0)
        XCTAssertEqual(argon.semantics, .fixedBoundary, "Argon at >0% usage must decode as .fixedBoundary")
    }

    func testRejectsArgonFiveHourBucketInPlaceOfWeekly() throws {
        let data = try argonPayload { groups in
            var buckets = groups[2]["buckets"] as! [[String: Any]]
            buckets[0]["bucketId"] = "gemini-argon-wtu-5h"
            buckets[0]["window"] = "5h"
            groups[2]["buckets"] = buckets
        }
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(data)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for an Argon 5h bucket, got \(error)")
                return
            }
        }
    }

    func testRejectsArgonWithOneBaseBucketMissing() throws {
        let data = try argonPayload { groups in
            let buckets = groups[1]["buckets"] as! [[String: Any]]
            groups[1]["buckets"] = buckets.filter { ($0["bucketId"] as? String) != "3p-weekly" }
        }
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(data)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload when 3p-weekly is missing beside Argon, got \(error)")
                return
            }
        }
    }

    func testRejectsArgonFixtureWithExtraUnexpectedBucket() throws {
        let data = try argonPayload { groups in
            groups.append([
                "displayName": "Extra",
                "buckets": [
                    [
                        "bucketId": "extra-5h",
                        "displayName": "Extra 5h",
                        "window": "5h",
                        "remainingFraction": 1,
                        "resetTime": "2026-10-22T22:54:36Z"
                    ] as [String: Any]
                ]
            ])
        }
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(data)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for an extra bucket beside Argon, got \(error)")
                return
            }
        }
    }

    func testOrdersPoolsGeminiThen3pThenArgonWhateverTheGroupOrder() throws {
        let data = try argonPayload { groups in
            groups.reverse()
        }
        let reading = try AntigravityQuotaDecoder.decode(data)
        XCTAssertEqual(reading.windows.count, 5)
        XCTAssertEqual(reading.pools.map { $0.pool.rawValue }, ["gemini", "3p", "gemini-argon-wtu"])
    }

    // MARK: - Weekly limits only (plan 2026-12-31-antigravity-weekly-only.md)

    /// A reconstruction, not a capture. The free set is the one a free account sent (plan
    /// 2026-12-31-antigravity-weekly-only.md). The two-group set is as VladiKogan/UsageAI PR 28 describes a Google AI
    /// Plus account (5 Nov 2026). It starts from the Argon capture, so the values are real ones from a paid account.
    /// `keeping` names the bucket ids to leave in. An emptied group is dropped.
    private func payload(keeping bucketIds: Set<String>) throws -> Data {
        try argonPayload { groups in
            groups = groups.compactMap { group in
                var group = group
                let kept = (group["buckets"] as! [[String: Any]]).filter { bucketIds.contains($0["bucketId"] as! String) }
                group["buckets"] = kept
                return kept.isEmpty ? nil : group
            }
        }
    }

    // T0. The free plan, the set that used to fail.
    func testDecodesGeminiWeeklyAlone() throws {
        let reading = try AntigravityQuotaDecoder.decode(payload(keeping: ["gemini-weekly"]))
        XCTAssertEqual(reading.windows.map(\.id.rawValue), ["antigravity.gemini-weekly"])
        XCTAssertEqual(reading.pools.map { $0.pool.rawValue }, ["gemini"])

        let gemini = try windowNamed("gemini-weekly", in: reading)
        XCTAssertEqual(gemini.used.used, (1.0 - 0.9142792) * 100, accuracy: 1e-5)
        XCTAssertEqual(gemini.resetsAt, try ProviderTimestamp.parse("2026-10-21T02:45:23Z"))
        XCTAssertEqual(gemini.semantics, .fixedBoundary)
    }

    // T1.
    func testDecodesWeeklyLimitForBothGroups() throws {
        let reading = try AntigravityQuotaDecoder.decode(payload(keeping: ["gemini-weekly", "3p-weekly"]))
        XCTAssertEqual(Set(reading.windows.map(\.id.rawValue)), ["antigravity.gemini-weekly", "antigravity.3p-weekly"])
        XCTAssertEqual(reading.pools.map { $0.pool.rawValue }, ["gemini", "3p"])

        let gemini = try windowNamed("gemini-weekly", in: reading)
        XCTAssertEqual(gemini.period, .weekly)
        XCTAssertEqual(gemini.used.used, (1.0 - 0.9142792) * 100, accuracy: 1e-5)
        XCTAssertEqual(gemini.resetsAt, try ProviderTimestamp.parse("2026-10-21T02:45:23Z"))
        XCTAssertEqual(gemini.semantics, .fixedBoundary)
    }

    // T2. The free account in steipete/CodexBar issue 3789 showed both limits at 100% with no refresh time.
    func testDecodesWeeklyOnlyPayloadWithBothLimitsUntouched() throws {
        let data = try argonPayload { groups in
            groups.removeLast()
            for index in groups.indices {
                var weekly = (groups[index]["buckets"] as! [[String: Any]]).filter { $0["window"] as? String == "weekly" }
                weekly[0]["remainingFraction"] = 1
                weekly[0]["resetTime"] = nil
                groups[index]["buckets"] = weekly
            }
        }
        let reading = try AntigravityQuotaDecoder.decode(data)
        XCTAssertEqual(reading.windows.count, 2)
        for window in reading.windows {
            XCTAssertEqual(window.used.used, 0)
            XCTAssertNil(window.resetsAt)
            XCTAssertEqual(window.semantics, .idleRolling)
        }
    }

    // T3. The accepted shapes are exact, not "any subset". The five known buckets make 31 non-empty sets. Four are
    // accepted, and each of the other 27 rejects the whole reading.
    func testRejectsEveryOtherReducedWindowSet() throws {
        let bucketIds = ["gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly", "gemini-argon-wtu-weekly"]
        let accepted: Set<Set<String>> = [
            ["gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"],
            ["gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly", "gemini-argon-wtu-weekly"],
            ["gemini-weekly"],
            ["gemini-weekly", "3p-weekly"],
        ]
        let everySet = (1..<(1 << bucketIds.count)).map { mask in
            Set(bucketIds.indices.filter { mask & (1 << $0) != 0 }.map { bucketIds[$0] })
        }
        let rejected = everySet.filter { !accepted.contains($0) }
        XCTAssertEqual(rejected.count, 27)
        for set in rejected {
            XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(payload(keeping: set)), "\(set.sorted())") { error in
                guard case ReadFailure.invalidPayload(let message) = error else {
                    return XCTFail("Expected invalidPayload for \(set.sorted()), got \(error)")
                }
                XCTAssertTrue(message.contains("expected window sets"), "\(set.sorted()) failed for another reason: \(message)")
            }
        }
    }

    // T4. The card and History read an absent 5h window from this policy.
    func testDescriptorSaysAnAbsentSessionIsNotAnInactiveOne() {
        XCTAssertFalse(AntigravityUsageReader.defaultDescriptor.presentation.showsInactiveSessionWhenAbsent)
    }

    /// The weekly buckets only, each at the fraction and reset given. A nil bucket is left out.
    private func weeklyOnlyPayload(gemini: IdleRuleBucket, threeP: IdleRuleBucket?) throws -> Data {
        try argonPayload { groups in
            groups.removeLast()
            if threeP == nil { groups.removeLast() }
            for (index, values) in [gemini, threeP].compactMap({ $0 }).enumerated() {
                var weekly = (groups[index]["buckets"] as! [[String: Any]]).filter { $0["window"] as? String == "weekly" }
                weekly[0]["remainingFraction"] = values.remainingFraction
                weekly[0]["resetTime"] = values.resetTime
                groups[index]["buckets"] = weekly
            }
        }
    }

    // T6. With no other dated 0% window to compare with, the payload cannot tell rolling from just reset, so the
    // decoder claims neither. The percentage and the reported reset are kept.
    func testLoneUnusedWeeklyWindowKeepsUnknownSemantics() throws {
        let unused = IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-18T13:50:00Z")
        let inUse = IdleRuleBucket(remainingFraction: 0.6, resetTime: "2026-10-20T09:00:00Z")
        let untouched = IdleRuleBucket(remainingFraction: 1, resetTime: nil)
        for (name, threeP) in [("alone", nil), ("beside a used 3p", inUse), ("beside an untouched 3p", untouched)] as [(String, IdleRuleBucket?)] {
            let reading = try AntigravityQuotaDecoder.decode(weeklyOnlyPayload(gemini: unused, threeP: threeP))
            let gemini = try windowNamed("gemini-weekly", in: reading)
            XCTAssertEqual(gemini.semantics, .unknown, name)
            XCTAssertEqual(gemini.used.used, 0, name)
            XCTAssertEqual(gemini.resetsAt, try ProviderTimestamp.parse("2026-10-18T13:50:00Z"), name)
        }
        let besideUsed = try AntigravityQuotaDecoder.decode(weeklyOnlyPayload(gemini: unused, threeP: inUse))
        XCTAssertEqual(try windowNamed("3p-weekly", in: besideUsed).semantics, .fixedBoundary)

        // The other way round: the lone unused window is in the 3p group.
        let lone3p = try AntigravityQuotaDecoder.decode(weeklyOnlyPayload(gemini: inUse, threeP: unused))
        XCTAssertEqual(try windowNamed("3p-weekly", in: lone3p).semantics, .unknown)
        XCTAssertEqual(try windowNamed("gemini-weekly", in: lone3p).semantics, .fixedBoundary)
    }

    // T6b. Two dated 0% weekly windows can be compared, so the payload rule still settles both.
    func testTwoUnusedWeeklyWindowsStillFollowThePayloadRule() throws {
        let later = IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-18T22:51:44Z")
        let earlier = IdleRuleBucket(remainingFraction: 1, resetTime: "2026-10-18T13:50:00Z")

        let equal = try AntigravityQuotaDecoder.decode(weeklyOnlyPayload(gemini: later, threeP: later))
        XCTAssertEqual(equal.windows.map(\.semantics), [.idleRolling, .idleRolling])

        let chained = try AntigravityQuotaDecoder.decode(weeklyOnlyPayload(gemini: later, threeP: earlier))
        XCTAssertEqual(try windowNamed("gemini-weekly", in: chained).semantics, .idleRolling)
        XCTAssertEqual(try windowNamed("3p-weekly", in: chained).semantics, .fixedBoundary)
    }

    // MARK: - Untouched windows (plan 2026-11-25-antigravity-untouched-window.md)

    private func assertInvalidPayload(
        _ data: Data,
        message expected: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(data), file: file, line: line) { error in
            guard case ReadFailure.invalidPayload(let message) = error else {
                XCTFail("Expected invalidPayload, got \(error)", file: file, line: line)
                return
            }
            XCTAssertEqual(message, expected, file: file, line: line)
        }
    }

    // T1. The 25 Nov 2026 capture: both "Claude and GPT models" buckets are untouched and carry no resetTime.
    func testDecodesCapturedUntouched3pFixture() throws {
        let reading = try AntigravityQuotaDecoder.decode(untouched3pFixtureData)
        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(reading.pools.map { $0.pool.rawValue }, ["gemini", "3p"])

        for id in ["3p-weekly", "3p-5h"] {
            let window = try windowNamed(id, in: reading)
            XCTAssertNil(window.resetsAt, "\(id) is untouched, so it has no reset")
            XCTAssertEqual(window.used.used, 0)
            XCTAssertEqual(window.semantics, .idleRolling)
        }

        let geminiWeekly = try windowNamed("gemini-weekly", in: reading)
        XCTAssertEqual(geminiWeekly.used.used, 18.056124, accuracy: 1e-5)
        XCTAssertEqual(geminiWeekly.resetsAt, try ProviderTimestamp.parse("2026-12-01T05:28:55Z"))
        XCTAssertEqual(geminiWeekly.semantics, .fixedBoundary)

        let gemini5h = try windowNamed("gemini-5h", in: reading)
        XCTAssertEqual(gemini5h.used.used, 0)
        XCTAssertEqual(gemini5h.resetsAt, try ProviderTimestamp.parse("2026-11-25T13:17:55Z"))
        XCTAssertEqual(gemini5h.semantics, .idleRolling, "the only dated 0% window has the latest start")
    }

    // T1b. Mark chose any pool on 25 Nov 2026, so an untouched Gemini bucket is accepted too.
    func testAcceptsAnUntouchedGeminiBucket() throws {
        let reading = try AntigravityQuotaDecoder.decode(makeValidPayload(gemini5hRemaining: "1", gemini5hReset: nil))
        let gemini5h = try windowNamed("gemini-5h", in: reading)
        XCTAssertNil(gemini5h.resetsAt)
        XCTAssertEqual(gemini5h.used.used, 0)
        XCTAssertEqual(gemini5h.semantics, .idleRolling)
    }

    // T2. A used bucket with no resetTime still fails the whole reading, in every pool and period.
    func testRejectsAnAbsentResetOnEachUsedBucket() {
        assertInvalidPayload(
            makeValidPayload(gemini5hRemaining: "0.5", gemini5hReset: nil),
            message: "Bucket 'gemini-5h' has no resetTime but is in use (remainingFraction 0.5)")
        assertInvalidPayload(
            makeValidPayload(geminiWkRemaining: "0.5", geminiWkReset: nil),
            message: "Bucket 'gemini-weekly' has no resetTime but is in use (remainingFraction 0.5)")
        assertInvalidPayload(
            makeValidPayload(threeP5hRemaining: "0.5", threeP5hReset: nil),
            message: "Bucket '3p-5h' has no resetTime but is in use (remainingFraction 0.5)")
        assertInvalidPayload(
            makeValidPayload(threePWkRemaining: "0.5", threePWkReset: nil),
            message: "Bucket '3p-weekly' has no resetTime but is in use (remainingFraction 0.5)")
    }

    // T2b. "Untouched" means a parsed fraction of exactly 1.0, not one close to it.
    func testRejectsAnAbsentResetJustBelowOne() {
        assertInvalidPayload(
            makeValidPayload(threePWkRemaining: "0.9999999", threePWkReset: nil),
            message: "Bucket '3p-weekly' has no resetTime but is in use (remainingFraction 0.9999999)")
    }

    // T2c. A disabled bucket with no reset is not known to be available, so it is withheld rather than shown at 100% left.
    // The other cases are in `WithheldWindowTests`.
    func testADisabledBucketWithNoResetIsWithheld() throws {
        let data = try argonPayloadFromUntouchedCapture { buckets in buckets[0]["disabled"] = true }
        let withheld = try AntigravityQuotaDecoder.decode(data)
        XCTAssertFalse(withheld.windows.contains { $0.id.rawValue == "antigravity.3p-weekly" })
        XCTAssertEqual(withheld.withheld?.map(\.id.rawValue), ["antigravity.3p-weekly"])
        XCTAssertEqual(withheld.withheld?.map(\.reason), [.unavailable])
        let enabled = try argonPayloadFromUntouchedCapture { buckets in buckets[0]["disabled"] = false }
        XCTAssertNil(try windowNamed("3p-weekly", in: AntigravityQuotaDecoder.decode(enabled)).resetsAt)
    }

    /// The untouched capture with its "Claude and GPT models" buckets edited. Bucket 0 is 3p-weekly.
    private func argonPayloadFromUntouchedCapture(editing3p edit: (inout [[String: Any]]) -> Void) throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: untouched3pFixtureData) as? [String: Any])
        var response = try XCTUnwrap(root["response"] as? [String: Any])
        var groups = try XCTUnwrap(response["groups"] as? [[String: Any]])
        var buckets = try XCTUnwrap(groups[1]["buckets"] as? [[String: Any]])
        XCTAssertEqual(buckets[0]["bucketId"] as? String, "3p-weekly")
        edit(&buckets)
        groups[1]["buckets"] = buckets
        response["groups"] = groups
        root["response"] = response
        return try JSONSerialization.data(withJSONObject: root)
    }

    // T3. At fraction 1 on a 3p bucket, where an absent key would be accepted, each bad reset keeps its own message.
    func testKeepsThreeDistinctResetDiagnosticsOnAnUntouchedBucket() {
        assertInvalidPayload(
            makeValidPayload(threeP5hReset: "null"),
            message: "Bucket '3p-5h' resetTime is not a string")
        assertInvalidPayload(
            makeValidPayload(threeP5hReset: "123"),
            message: "Bucket '3p-5h' resetTime is not a string")
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(makeValidPayload(threeP5hReset: "\"not-a-date\""))) { error in
            guard case ReadFailure.invalidPayload(let message) = error else {
                XCTFail("Expected invalidPayload, got \(error)")
                return
            }
            XCTAssertTrue(
                message.hasPrefix("Bucket '3p-5h' unparseable resetTime 'not-a-date': "),
                "got \(message)")
        }
    }

    // T4. Untouched windows take no part in the payload rule and come back unchanged. Gemini 5h starts at 07:00,
    // an hour before Gemini weekly's 08:00, so it is chained and keeps its reset.
    func testPayloadRuleLeavesUntouchedWindowsOut() throws {
        let data = try idleRulePayload(
            gemini5h: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-11-25T12:00:00Z"),
            geminiWeekly: IdleRuleBucket(remainingFraction: 1, resetTime: "2026-12-02T08:00:00Z"),
            threeP5h: IdleRuleBucket(remainingFraction: 1, resetTime: nil),
            threePWeekly: IdleRuleBucket(remainingFraction: 1, resetTime: nil)
        )
        let reading = try AntigravityQuotaDecoder.decode(data)
        XCTAssertEqual(reading.windows.map(\.id.rawValue), [
            "antigravity.gemini-5h", "antigravity.gemini-weekly", "antigravity.3p-5h", "antigravity.3p-weekly",
        ])

        let gemini5h = try windowNamed("gemini-5h", in: reading)
        XCTAssertEqual(gemini5h.semantics, .fixedBoundary)
        XCTAssertEqual(gemini5h.resetsAt, try ProviderTimestamp.parse("2026-11-25T12:00:00Z"))
        XCTAssertEqual(try windowNamed("gemini-weekly", in: reading).semantics, .idleRolling)
        for id in ["3p-5h", "3p-weekly"] {
            let window = try windowNamed(id, in: reading)
            XCTAssertNil(window.resetsAt)
            XCTAssertEqual(window.semantics, .idleRolling)
        }
    }
}
