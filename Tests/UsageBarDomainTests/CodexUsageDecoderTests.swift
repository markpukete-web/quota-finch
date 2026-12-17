import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders

final class CodexUsageDecoderTests: XCTestCase {
    private var fixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/codex-oauth-usage.json")
        return try! Data(contentsOf: url)
    }

    private var additionalFixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/codex-oauth-usage-additional-limits.json")
        return try! Data(contentsOf: url)
    }

    private var multipleLimitsFixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/codex-oauth-usage-multiple-limits.json")
        return try! Data(contentsOf: url)
    }

    private var defaultScope: CredentialFingerprint {
        CredentialFingerprint(of: SecretString("acc-test"))
    }

    private func decode(
        _ data: Data,
        expectedAccountScope: CredentialFingerprint? = nil
    ) throws -> ProviderReading {
        try CodexUsageDecoder.decode(data, expectedAccountScope: expectedAccountScope ?? defaultScope)
    }

    private func makeAdditionalBucket(
        meteredFeature: Any? = "base_model_inference",
        limitName: Any? = "gpt-reserve",
        used: Any = 0,
        duration: Any = 604800,
        resetAt: Any = 1788271928,
        resetAfterSeconds: Any? = 604800,
        windowSlot: String = "primary_window",
        allowed: Any? = true,
        limitReached: Any? = false,
        customRateLimit: [String: Any]? = nil
    ) -> [String: Any] {
        var rateLimit: [String: Any] = [:]
        if let customRateLimit = customRateLimit {
            rateLimit = customRateLimit
        } else {
            if let allowed = allowed {
                rateLimit["allowed"] = allowed
            }
            if let limitReached = limitReached {
                rateLimit["limit_reached"] = limitReached
            }
            var windowObj: [String: Any] = [
                "used_percent": used,
                "limit_window_seconds": duration,
                "reset_at": resetAt
            ]
            if let resetAfterSeconds {
                windowObj["reset_after_seconds"] = resetAfterSeconds
            }
            if windowSlot == "primary_window" {
                rateLimit["primary_window"] = windowObj
                rateLimit["secondary_window"] = NSNull()
            } else if windowSlot == "secondary_window" {
                rateLimit["primary_window"] = NSNull()
                rateLimit["secondary_window"] = windowObj
            } else if windowSlot == "both" {
                rateLimit["primary_window"] = windowObj
                rateLimit["secondary_window"] = windowObj
            }
        }
        var bucket: [String: Any] = [
            "rate_limit": rateLimit
        ]
        if let meteredFeature {
            bucket["metered_feature"] = meteredFeature
        }
        if let limitName {
            bucket["limit_name"] = limitName
        }
        return bucket
    }

    private func makePayload(
        primaryUsed: Any = 74,
        primaryDuration: Any = 18000,
        primaryResetAt: Any = 1787762376,
        primaryResetAfterSeconds: Any? = 14907,
        secondaryUsed: Any = 13,
        secondaryDuration: Any = 604800,
        secondaryResetAt: Any = 1788271928,
        secondaryResetAfterSeconds: Any? = 524459,
        allowed: Any? = true,
        limitReached: Any? = false,
        codeReviewRateLimit: Any? = NSNull(),
        additionalRateLimits: Any? = NSNull(),
        accountId: Any? = "acc-test",
        userId: Any? = "usr-test",
        email: Any? = "test@usagebar.test.invalid",
        planType: Any? = "plus",
        credits: Any? = nil
    ) -> Data {
        var primaryWindow: [String: Any] = [
            "used_percent": primaryUsed,
            "limit_window_seconds": primaryDuration,
            "reset_at": primaryResetAt
        ]
        if let primaryResetAfterSeconds {
            primaryWindow["reset_after_seconds"] = primaryResetAfterSeconds
        }

        var secondaryWindow: [String: Any] = [
            "used_percent": secondaryUsed,
            "limit_window_seconds": secondaryDuration,
            "reset_at": secondaryResetAt
        ]
        if let secondaryResetAfterSeconds {
            secondaryWindow["reset_after_seconds"] = secondaryResetAfterSeconds
        }

        var rateLimit: [String: Any] = [
            "primary_window": primaryWindow,
            "secondary_window": secondaryWindow
        ]
        if let allowed {
            rateLimit["allowed"] = allowed
        }
        if let limitReached {
            rateLimit["limit_reached"] = limitReached
        }

        var root: [String: Any] = [
            "rate_limit": rateLimit
        ]
        if let accountId {
            root["account_id"] = accountId
        }
        if let userId {
            root["user_id"] = userId
        }
        if let email {
            root["email"] = email
        }
        if let planType {
            root["plan_type"] = planType
        }
        if let codeReviewRateLimit {
            root["code_review_rate_limit"] = codeReviewRateLimit
        }
        if let additionalRateLimits {
            root["additional_rate_limits"] = additionalRateLimits
        }
        if let credits {
            root["credits"] = credits
        }

        return try! JSONSerialization.data(withJSONObject: root, options: [])
    }

    // MARK: - 1. Fixture & Structural Completeness

    func testCapturedFixtureDecodesBothStructurallyIdentifiedWindows() throws {
        let expectedAccountScope = CredentialFingerprint(of: SecretString("acc_synthetic_test_account_0001"))
        let reading = try decode(fixtureData, expectedAccountScope: expectedAccountScope)

        XCTAssertEqual(reading.windows.count, 2)
        XCTAssertEqual(reading.pools.count, 1)

        let pool = reading.pools[0]
        XCTAssertEqual(pool.pool.rawValue, "codex.subscription")
        XCTAssertEqual(pool.displayName, "Codex subscription")

        let primary = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "codex.primary" })
        XCTAssertEqual(primary.pool.rawValue, "codex.subscription")
        XCTAssertEqual(primary.period, .session)
        XCTAssertEqual(primary.displayLabel, "5h")
        XCTAssertEqual(primary.used.used, 74.0)
        XCTAssertEqual(primary.resetsAt, Date(timeIntervalSince1970: 1787762376))

        let secondary = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "codex.secondary" })
        XCTAssertEqual(secondary.pool.rawValue, "codex.subscription")
        XCTAssertEqual(secondary.period, .weekly)
        XCTAssertEqual(secondary.displayLabel, "7d")
        XCTAssertEqual(secondary.used.used, 13.0)
        XCTAssertEqual(secondary.resetsAt, Date(timeIntervalSince1970: 1788271928))

        // Mismatched expectedAccountScope with user_id or email sentinel fails
        let userScope = CredentialFingerprint(of: SecretString("usr_synthetic_test_user_0001"))
        XCTAssertThrowsError(try decode(fixtureData, expectedAccountScope: userScope)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for user_id fingerprint mismatch, got \(error)")
                return
            }
        }

        let emailScope = CredentialFingerprint(of: SecretString("synthetic-codex-user@usagebar.test.invalid"))
        XCTAssertThrowsError(try decode(fixtureData, expectedAccountScope: emailScope)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for email fingerprint mismatch, got \(error)")
                return
            }
        }
    }

    func testCapturedFixtureWithAdditionalRateLimitsDecodesThreeWindowsAndTwoPools() throws {
        let expectedAccountScope = CredentialFingerprint(of: SecretString("acc_synthetic_test_account_0001"))
        let reading = try decode(additionalFixtureData, expectedAccountScope: expectedAccountScope)

        XCTAssertEqual(reading.windows.count, 3)
        XCTAssertEqual(reading.pools.count, 2)

        let pool0 = reading.pools[0]
        XCTAssertEqual(pool0.pool.rawValue, "codex.subscription")
        XCTAssertEqual(pool0.displayName, "Codex subscription")

        let pool1 = reading.pools[1]
        XCTAssertEqual(pool1.pool.rawValue, "codex.base-model-inference")
        XCTAssertEqual(pool1.displayName, "gpt-reserve")

        let primary = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "codex.primary" })
        XCTAssertEqual(primary.pool.rawValue, "codex.subscription")
        XCTAssertEqual(primary.period, .session)
        XCTAssertEqual(primary.displayLabel, "5h")
        XCTAssertEqual(primary.used.used, 74.0)
        XCTAssertEqual(primary.resetsAt, Date(timeIntervalSince1970: 1787762376))
        XCTAssertEqual(primary.semantics, .fixedBoundary)

        let secondary = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "codex.secondary" })
        XCTAssertEqual(secondary.pool.rawValue, "codex.subscription")
        XCTAssertEqual(secondary.period, .weekly)
        XCTAssertEqual(secondary.displayLabel, "7d")
        XCTAssertEqual(secondary.used.used, 13.0)
        XCTAssertEqual(secondary.resetsAt, Date(timeIntervalSince1970: 1788271928))
        XCTAssertEqual(secondary.semantics, .fixedBoundary)

        let additional = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "codex.base-model-inference.weekly" })
        XCTAssertEqual(additional.pool.rawValue, "codex.base-model-inference")
        XCTAssertEqual(additional.period, .weekly)
        XCTAssertEqual(additional.displayLabel, "7d")
        XCTAssertEqual(additional.used.used, 0.0)
        XCTAssertEqual(additional.resetsAt, Date(timeIntervalSince1970: 1788919925))
        // Unused: 0% with reset_after_seconds equal to its length, so it rolls while idle (D1, 14 Dec 2026).
        XCTAssertEqual(additional.semantics, .idleRolling)
    }

    func testCapturedMultipleAdditionalLimitsDecodeEveryWindow() throws {
        let reading = try decode(multipleLimitsFixtureData)

        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(reading.pools.count, 3)

        let basePool = try XCTUnwrap(reading.pools.first { $0.pool.rawValue == "codex.subscription" })
        XCTAssertEqual(basePool.displayName, "Codex subscription")

        let reservePool = try XCTUnwrap(reading.pools.first { $0.pool.rawValue == "codex.base-model-inference" })
        XCTAssertEqual(reservePool.displayName, "gpt-reserve")

        let sparkPool = try XCTUnwrap(reading.pools.first { $0.pool.rawValue == "codex.extra.d62616d234d82d5e7e4593f3112e1eefe54104f9" })
        XCTAssertEqual(sparkPool.displayName, "GPT-5.3-Codex-Spark")

        // Base weekly window (primary slot in json, but 604800s duration -> weekly -> codex.secondary)
        let baseWeekly = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "codex.secondary" })
        XCTAssertEqual(baseWeekly.pool.rawValue, "codex.subscription")
        XCTAssertEqual(baseWeekly.period, .weekly)
        XCTAssertEqual(baseWeekly.displayLabel, "7d")
        XCTAssertEqual(baseWeekly.used.used, 43.0)
        XCTAssertEqual(baseWeekly.resetsAt, Date(timeIntervalSince1970: 1789288398))
        XCTAssertEqual(baseWeekly.semantics, .fixedBoundary)

        // Spark session window
        let sparkSession = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "codex.extra.d62616d234d82d5e7e4593f3112e1eefe54104f9.session" })
        XCTAssertEqual(sparkSession.pool.rawValue, "codex.extra.d62616d234d82d5e7e4593f3112e1eefe54104f9")
        XCTAssertEqual(sparkSession.period, .session)
        XCTAssertEqual(sparkSession.displayLabel, "5h")
        XCTAssertEqual(sparkSession.used.used, 0.0)
        XCTAssertEqual(sparkSession.resetsAt, Date(timeIntervalSince1970: 1788717604))
        // Unused: 0% with reset_after_seconds equal to its length, so it rolls while idle (D1, 14 Dec 2026).
        XCTAssertEqual(sparkSession.semantics, .idleRolling)

        // Spark weekly window
        let sparkWeekly = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "codex.extra.d62616d234d82d5e7e4593f3112e1eefe54104f9.weekly" })
        XCTAssertEqual(sparkWeekly.pool.rawValue, "codex.extra.d62616d234d82d5e7e4593f3112e1eefe54104f9")
        XCTAssertEqual(sparkWeekly.period, .weekly)
        XCTAssertEqual(sparkWeekly.displayLabel, "7d")
        XCTAssertEqual(sparkWeekly.used.used, 0.0)
        XCTAssertEqual(sparkWeekly.resetsAt, Date(timeIntervalSince1970: 1789288390))
        XCTAssertEqual(sparkWeekly.semantics, .fixedBoundary)

        // Reserve weekly window
        let reserveWeekly = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "codex.base-model-inference.weekly" })
        XCTAssertEqual(reserveWeekly.pool.rawValue, "codex.base-model-inference")
        XCTAssertEqual(reserveWeekly.period, .weekly)
        XCTAssertEqual(reserveWeekly.displayLabel, "7d")
        XCTAssertEqual(reserveWeekly.used.used, 0.0)
        XCTAssertEqual(reserveWeekly.resetsAt, Date(timeIntervalSince1970: 1789288390))
        XCTAssertEqual(reserveWeekly.semantics, .fixedBoundary)
    }

    // MARK: - 2. Orientation and Scale

    func testUsedPercentMapsDirectlyWithoutInversionMultiplicationOrClamp() throws {
        // 0% -> 0% used
        let zeroPayload = makePayload(primaryUsed: 0, secondaryUsed: 0)
        let zeroReading = try decode(zeroPayload)
        XCTAssertEqual(zeroReading.windows[0].used.used, 0.0)
        XCTAssertEqual(zeroReading.windows[1].used.used, 0.0)

        // 50% -> 50% used
        let fiftyPayload = makePayload(primaryUsed: 50, secondaryUsed: 50)
        let fiftyReading = try decode(fiftyPayload)
        XCTAssertEqual(fiftyReading.windows[0].used.used, 50.0)
        XCTAssertEqual(fiftyReading.windows[1].used.used, 50.0)

        // 100% -> 100% used
        let hundredPayload = makePayload(primaryUsed: 100, secondaryUsed: 100)
        let hundredReading = try decode(hundredPayload)
        XCTAssertEqual(hundredReading.windows[0].used.used, 100.0)
        XCTAssertEqual(hundredReading.windows[1].used.used, 100.0)
    }

    func testFractionalUsedPercentIsAcceptedButBooleanAndOutOfRangeReject() throws {
        // Finite fraction: 74.5 -> 74.5%
        let fractionPayload = makePayload(primaryUsed: 74.5)
        let fractionReading = try decode(fractionPayload)
        XCTAssertEqual(fractionReading.windows[0].used.used, 74.5)

        // Boolean values must reject even though NSNumber bridges them
        let boolTruePayload = makePayload(primaryUsed: true)
        XCTAssertThrowsError(try decode(boolTruePayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for boolean, got \(error)")
                return
            }
        }

        let boolFalsePayload = makePayload(primaryUsed: false)
        XCTAssertThrowsError(try decode(boolFalsePayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for boolean, got \(error)")
                return
            }
        }

        // Non-finite JSON numbers (NaN, Infinity, -Infinity)
        let nanJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": NaN,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(nanJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for NaN used_percent, got \(error)")
                return
            }
        }

        let infJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": Infinity,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(infJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for +Infinity used_percent, got \(error)")
                return
            }
        }

        let negInfJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": -Infinity,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(negInfJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for -Infinity used_percent, got \(error)")
                return
            }
        }

        // Out of range: negative with sentinel check (error message must not interpolate wire value)
        let negativePayload = makePayload(primaryUsed: -42.5)
        XCTAssertThrowsError(try decode(negativePayload)) { error in
            guard case let ReadFailure.invalidPayload(message) = error else {
                XCTFail("Expected invalidPayload for negative used_percent, got \(error)")
                return
            }
            XCTAssertFalse(message.contains("-42.5"), "Error message must not interpolate raw wire value")
        }

        // Out of range: > 100 with sentinel check
        let overHundredPayload = makePayload(primaryUsed: 150.0)
        XCTAssertThrowsError(try decode(overHundredPayload)) { error in
            guard case let ReadFailure.invalidPayload(message) = error else {
                XCTFail("Expected invalidPayload for >100 used_percent, got \(error)")
                return
            }
            XCTAssertFalse(message.contains("150.0"), "Error message must not interpolate raw wire value")
        }

        // Numeric string rejects
        let stringPayload = makePayload(primaryUsed: "74")
        XCTAssertThrowsError(try decode(stringPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for string used_percent, got \(error)")
                return
            }
        }
    }

    // MARK: - 3. Number-Kind Discipline

    func testRequiredIntegralDurationsRejectFractionAndNumericString() throws {
        // Integer duration (18000, 604800) in raw JSON is accepted
        let rawIntegerDurationJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        let readingIntDuration = try decode(rawIntegerDurationJson)
        XCTAssertEqual(readingIntDuration.windows.count, 2)

        // Mathematically integral durations with .0 (18000.0, 604800.0) in raw JSON are accepted
        let rawFloatIntegralJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000.0,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800.0,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        let readingFloatDuration = try decode(rawFloatIntegralJson)
        XCTAssertEqual(readingFloatDuration.windows.count, 2)

        // Integral duration in exponent notation (1.8e4 == 18000) in raw JSON is accepted
        let rawExponentIntegralJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 1.8e4,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        let readingExponentDuration = try decode(rawExponentIntegralJson)
        XCTAssertEqual(readingExponentDuration.windows.count, 2)

        // Fractional duration (18000.5) in raw JSON rejects
        let rawFractionDurationJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000.5,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawFractionDurationJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for fractional duration, got \(error)")
                return
            }
        }

        // Numeric string duration rejects
        let stringDurationPayload = makePayload(primaryDuration: "18000")
        XCTAssertThrowsError(try decode(stringDurationPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for string duration, got \(error)")
                return
            }
        }

        // Boolean duration rejects
        let boolDurationPayload = makePayload(primaryDuration: true)
        XCTAssertThrowsError(try decode(boolDurationPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for boolean duration, got \(error)")
                return
            }
        }

        // Wrong/unsupported duration rejects as unsupportedPayload without interpolating wire values
        let wrongDurationPayload = makePayload(primaryDuration: 3600)
        XCTAssertThrowsError(try decode(wrongDurationPayload)) { error in
            guard case let ReadFailure.unsupportedPayload(message) = error else {
                XCTFail("Expected unsupportedPayload for wrong duration, got \(error)")
                return
            }
            XCTAssertFalse(message.contains("3600"), "Error message must not interpolate wire duration")
            XCTAssertFalse(message.contains("18000"), "Error message must not interpolate expected duration")
        }

        // Int.max + 1 duration (9223372036854775808) in raw JSON rejects on overflow without crashing
        let rawIntMaxPlusOneJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 9223372036854775808,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawIntMaxPlusOneJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for 9223372036854775808 duration, got \(error)")
                return
            }
        }

        // 0e100 duration in raw JSON evaluates to integer 0 (which then fails expected duration match rather than overflowing)
        let rawZeroExponentDurationJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 0e100,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawZeroExponentDurationJson)) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected unsupportedPayload (wrong duration 0) for 0e100, got \(error)")
                return
            }
        }

        // 1e100 huge exponent duration in raw JSON rejects on overflow without crashing
        let raw1e100DurationJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 1e100,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(raw1e100DurationJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for 1e100 duration, got \(error)")
                return
            }
        }

        // 1e20 huge exponent duration in raw JSON rejects on overflow without crashing
        let rawHugeExponentDurationJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 1e20,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawHugeExponentDurationJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for 1e20 duration, got \(error)")
                return
            }
        }

        // Out-of-Int decimal duration (100000000000000000000) in raw JSON rejects without crashing the process
        let hugeDurationJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 100000000000000000000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(hugeDurationJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for out-of-Int duration, got \(error)")
                return
            }
        }

        // Secondary fractional duration in raw JSON rejects
        let rawSecondaryFractionJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800.5,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawSecondaryFractionJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for secondary fractional duration, got \(error)")
                return
            }
        }
    }

    // MARK: - 4. Exact Reset Selection

    func testResetAtIsExactAndConflictingResetAfterSecondsIsIgnored() throws {
        // Exact reset_at used; conflicting reset_after_seconds ignored
        let payload = makePayload(
            primaryResetAt: 1787762376,
            primaryResetAfterSeconds: 999999
        )
        let reading = try decode(payload)
        XCTAssertEqual(reading.windows[0].resetsAt, Date(timeIntervalSince1970: 1787762376))

        // Mathematically integral reset_at in raw JSON (1787762376.0) is accepted
        let rawFloatIntegralResetJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376.0
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        let readingFloatReset = try decode(rawFloatIntegralResetJson)
        XCTAssertEqual(readingFloatReset.windows[0].resetsAt, Date(timeIntervalSince1970: 1787762376))

        // Missing reset_at rejects
        let missingResetJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(missingResetJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for missing reset_at, got \(error)")
                return
            }
        }

        // Null reset_at rejects
        let nullResetPayload = makePayload(primaryResetAt: NSNull())
        XCTAssertThrowsError(try decode(nullResetPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for null reset_at, got \(error)")
                return
            }
        }

        // Fractional reset_at in raw JSON (1787762376.5) rejects
        let rawFractionResetJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376.5
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawFractionResetJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for fractional reset_at, got \(error)")
                return
            }
        }

        // Sub-second precision reset_at in raw JSON rejects
        let rawSubSecondResetJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376.123456
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawSubSecondResetJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for sub-second precision reset_at, got \(error)")
                return
            }
        }

        // Fractional value below local Double ULP in raw JSON rejects
        let subUlpFractionResetJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376.0000000000000000000000000000000000000000001
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(subUlpFractionResetJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for sub-ULP fractional reset_at, got \(error)")
                return
            }
        }

        // 2^53 - 1 timestamp (9007199254740991) in raw JSON is accepted exactly as the maximum valid Date timestamp
        let rawMaxExactResetJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 9007199254740991
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        let readingMaxExactReset = try decode(rawMaxExactResetJson)
        XCTAssertEqual(readingMaxExactReset.windows[0].resetsAt, Date(timeIntervalSince1970: 9007199254740991))

        // 2^53 timestamp (9007199254740992) in raw JSON rejects as the first excluded value to preserve Date fidelity
        let rawFirstExcludedResetJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 9007199254740992
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawFirstExcludedResetJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for 2^53 (9007199254740992) reset_at, got \(error)")
                return
            }
        }

        // 2^53 + 1 timestamp (9007199254740993) in raw JSON rejects to preserve Date fidelity
        let rawResetPrecisionLossJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 9007199254740993
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawResetPrecisionLossJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for 2^53+1 reset_at, got \(error)")
                return
            }
        }

        // Numeric string reset_at rejects
        let stringResetPayload = makePayload(primaryResetAt: "1787762376")
        XCTAssertThrowsError(try decode(stringResetPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for string reset_at, got \(error)")
                return
            }
        }

        // Boolean reset_at rejects
        let boolResetPayload = makePayload(primaryResetAt: true)
        XCTAssertThrowsError(try decode(boolResetPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for boolean reset_at, got \(error)")
                return
            }
        }

        // Negative reset_at rejects
        let negativeResetPayload = makePayload(primaryResetAt: -1)
        XCTAssertThrowsError(try decode(negativeResetPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for negative reset_at, got \(error)")
                return
            }
        }

        let negativeLargeResetPayload = makePayload(primaryResetAt: -100)
        XCTAssertThrowsError(try decode(negativeLargeResetPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for negative reset_at -100, got \(error)")
                return
            }
        }

        // Unrepresentable / out of range epochs
        let unrepresentableEpochPayload = makePayload(primaryResetAt: 1e25)
        XCTAssertThrowsError(try decode(unrepresentableEpochPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for 1e25 reset_at, got \(error)")
                return
            }
        }

        let nanResetJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": NaN
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(nanResetJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for NaN reset_at, got \(error)")
                return
            }
        }

        let infResetJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": Infinity
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(infResetJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for Infinity reset_at, got \(error)")
                return
            }
        }
    }

    // MARK: - 5. Completeness & Rejection of Partial Salvage

    func testMissingOrMalformedRequiredWindowRejectsWholeSnapshot() throws {
        // Missing primary_window
        let jsonWithoutPrimary = """
        {
            "rate_limit": {
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        // Single secondary window without primary
        let readingWithoutPrimary = try decode(jsonWithoutPrimary)
        XCTAssertEqual(readingWithoutPrimary.windows.count, 1)
        XCTAssertEqual(readingWithoutPrimary.windows[0].id.rawValue, "codex.secondary")
        XCTAssertEqual(readingWithoutPrimary.windows[0].period, .weekly)
        XCTAssertEqual(readingWithoutPrimary.windows[0].used.used, 13.0)

        // Null primary_window
        let jsonNullPrimary = """
        {
            "rate_limit": {
                "primary_window": null,
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        let readingNullPrimary = try decode(jsonNullPrimary)
        XCTAssertEqual(readingNullPrimary.windows.count, 1)
        XCTAssertEqual(readingNullPrimary.windows[0].id.rawValue, "codex.secondary")

        // Missing secondary_window
        let jsonWithoutSecondary = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                }
            }
        }
        """.data(using: .utf8)!
        let readingWithoutSecondary = try decode(jsonWithoutSecondary)
        XCTAssertEqual(readingWithoutSecondary.windows.count, 1)
        XCTAssertEqual(readingWithoutSecondary.windows[0].id.rawValue, "codex.primary")
        XCTAssertEqual(readingWithoutSecondary.windows[0].period, .session)
        XCTAssertEqual(readingWithoutSecondary.windows[0].used.used, 74.0)

        // Null secondary_window
        let jsonNullSecondary = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": null
            }
        }
        """.data(using: .utf8)!
        let readingNullSecondary = try decode(jsonNullSecondary)
        XCTAssertEqual(readingNullSecondary.windows.count, 1)
        XCTAssertEqual(readingNullSecondary.windows[0].id.rawValue, "codex.primary")

        // Both primary and secondary null rejects as invalidPayload
        let jsonBothNull = """
        {
            "rate_limit": {
                "primary_window": null,
                "secondary_window": null
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(jsonBothNull)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for both null windows, got \(error)")
                return
            }
        }

        // Empty rate_limit rejects as invalidPayload
        let jsonEmptyRateLimit = """
        {
            "rate_limit": {}
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(jsonEmptyRateLimit)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for empty rate_limit, got \(error)")
                return
            }
        }

        // Non-object present slot rejects as invalidPayload
        let jsonNonObjectSlot = """
        {
            "rate_limit": {
                "primary_window": "invalid",
                "secondary_window": null
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(jsonNonObjectSlot)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for non-object slot, got \(error)")
                return
            }
        }

        // Missing rate_limit
        let jsonWithoutRateLimit = """
        {
            "user_id": "test"
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(jsonWithoutRateLimit)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for missing rate_limit, got \(error)")
                return
            }
        }

        // Null rate_limit
        let jsonNullRateLimit = """
        {
            "rate_limit": null
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(jsonNullRateLimit)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for null rate_limit, got \(error)")
                return
            }
        }

        // Duplicate rate_limit object container
        let jsonDuplicateRateLimit = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "rate_limit": {
                "primary_window": {
                    "used_percent": 20,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(jsonDuplicateRateLimit)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for duplicate rate_limit container, got \(error)")
                return
            }
        }

        // Duplicate primary_window container
        let jsonDuplicatePrimary = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "primary_window": {
                    "used_percent": 10,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(jsonDuplicatePrimary)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for duplicate primary_window, got \(error)")
                return
            }
        }

        // Duplicate secondary_window container
        let jsonDuplicateSecondary = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                },
                "secondary_window": {
                    "used_percent": 50,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(jsonDuplicateSecondary)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for duplicate secondary_window, got \(error)")
                return
            }
        }

        // Duplicate selected field inside window (e.g. used_percent)
        let jsonDuplicateUsedPercent = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "used_percent": 80,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(jsonDuplicateUsedPercent)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for duplicate used_percent, got \(error)")
                return
            }
        }

        // Unrelated duplicate key inside ignored metadata / presentation object STILL decodes
        let jsonUnrelatedDuplicate = """
        {
            "promo": {
                "unrelated": 1,
                "unrelated": 2
            },
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        let readingWithUnrelatedDuplicate = try decode(jsonUnrelatedDuplicate)
        XCTAssertEqual(readingWithUnrelatedDuplicate.windows.count, 2)
        XCTAssertEqual(readingWithUnrelatedDuplicate.windows[0].used.used, 74.0)

        // Ignored duplicate in the FIRST array element STILL decodes (even with policy-named key)
        let jsonFirstArrayElementDuplicate = """
        {
            "promo": [
                {
                    "rate_limit": 1,
                    "rate_limit": 2
                },
                {
                    "name": "second_element"
                }
            ],
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        let readingFirstElem = try decode(jsonFirstArrayElementDuplicate)
        XCTAssertEqual(readingFirstElem.windows.count, 2)
        XCTAssertEqual(readingFirstElem.windows[0].used.used, 74.0)

        // Ignored duplicate in a SUBSEQUENT array element STILL decodes
        let jsonSubsequentArrayElementDuplicate = """
        {
            "promo": [
                {
                    "name": "first_element"
                },
                {
                    "rate_limit": 1,
                    "rate_limit": 2
                }
            ],
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        let readingSubsequentElem = try decode(jsonSubsequentArrayElementDuplicate)
        XCTAssertEqual(readingSubsequentElem.windows.count, 2)
        XCTAssertEqual(readingSubsequentElem.windows[0].used.used, 74.0)

        // Ignored duplicate in a NESTED array element STILL decodes
        let jsonNestedArrayElementDuplicate = """
        {
            "promo": [
                [
                    {
                        "rate_limit": 1,
                        "rate_limit": 2
                    }
                ]
            ],
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        let readingNestedElem = try decode(jsonNestedArrayElementDuplicate)
        XCTAssertEqual(readingNestedElem.windows.count, 2)
        XCTAssertEqual(readingNestedElem.windows[0].used.used, 74.0)

        // MARK: - Escape Canonicalization Regression Matrix

        // 1. Plain key followed by escape-equivalent key rejects as duplicate
        let jsonPlainThenEscapeDuplicate = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "\\u0075sed_percent": 99,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(jsonPlainThenEscapeDuplicate)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for plain key followed by escape-equivalent key, got \(error)")
                return
            }
        }

        // 2. Escape-equivalent key followed by plain key rejects as duplicate
        let jsonEscapeThenPlainDuplicate = """
        {
            "rate_limit": {
                "primary_window": {
                    "\\u0075sed_percent": 74,
                    "used_percent": 99,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(jsonEscapeThenPlainDuplicate)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for escape-equivalent key followed by plain key, got \(error)")
                return
            }
        }

        // 3. Duplicate root rate_limit using escape
        let jsonDuplicateRootEscape = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "\\u0072ate_limit": {
                "primary_window": {
                    "used_percent": 20,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(jsonDuplicateRootEscape)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for duplicate root rate_limit with escape, got \(error)")
                return
            }
        }

        // 4. Duplicate primary_window using escape
        let jsonDuplicatePrimaryEscape = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "\\u0070rimary_window": {
                    "used_percent": 10,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(jsonDuplicatePrimaryEscape)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for duplicate primary_window with escape, got \(error)")
                return
            }
        }

        // 5. Duplicate window scalar using escape
        let jsonDuplicateScalarEscape = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "\\u006cimit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(jsonDuplicateScalarEscape)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for duplicate window scalar with escape, got \(error)")
                return
            }
        }

        // 6. Single escaped selected keys that MUST decode successfully
        let jsonSingleEscapedSelectedKeys = """
        {
            "rate_limit": {
                "primary_window": {
                    "\\u0075sed_percent": 74,
                    "\\u006cimit_window_seconds": 18000,
                    "\\u0072eset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        let readingEscapedScalars = try decode(jsonSingleEscapedSelectedKeys)
        XCTAssertEqual(readingEscapedScalars.windows.count, 2)
        XCTAssertEqual(readingEscapedScalars.windows[0].used.used, 74.0)
        XCTAssertEqual(readingEscapedScalars.windows[0].resetsAt, Date(timeIntervalSince1970: 1787762376))

        // 7. Escaped selected ancestor with ordinary descendants that MUST decode successfully
        let jsonEscapedAncestorOrdinaryDescendants = """
        {
            "\\u0072ate_limit": {
                "\\u0070rimary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "\\u0073econdary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        let readingEscapedAncestors = try decode(jsonEscapedAncestorOrdinaryDescendants)
        XCTAssertEqual(readingEscapedAncestors.windows.count, 2)
        XCTAssertEqual(readingEscapedAncestors.windows[0].used.used, 74.0)
        XCTAssertEqual(readingEscapedAncestors.windows[1].used.used, 13.0)

        // MARK: - Hostile Ignored Metadata Regressions (Placed After Real Windows)

        func assertStandardRealWindows(_ reading: ProviderReading) {
            XCTAssertEqual(reading.windows.count, 2)
            XCTAssertEqual(reading.pools.count, 1)
            XCTAssertEqual(reading.pools[0].pool.rawValue, "codex.subscription")

            guard let primary = reading.windows.first(where: { $0.id.rawValue == "codex.primary" }),
                  let secondary = reading.windows.first(where: { $0.id.rawValue == "codex.secondary" }) else {
                XCTFail("Missing primary or secondary window")
                return
            }

            XCTAssertEqual(primary.pool.rawValue, "codex.subscription")
            XCTAssertEqual(primary.period, .session)
            XCTAssertEqual(primary.displayLabel, "5h")
            XCTAssertEqual(primary.used.used, 74.0)
            XCTAssertEqual(primary.resetsAt, Date(timeIntervalSince1970: 1787762376))

            XCTAssertEqual(secondary.pool.rawValue, "codex.subscription")
            XCTAssertEqual(secondary.period, .weekly)
            XCTAssertEqual(secondary.displayLabel, "7d")
            XCTAssertEqual(secondary.used.used, 13.0)
            XCTAssertEqual(secondary.resetsAt, Date(timeIntervalSince1970: 1788271928))
        }

        // 1. Literal root key "rate_limit.primary_window"
        let jsonHostileLiteralDottedPrimary = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "rate_limit.primary_window": {
                "used_percent": 99,
                "limit_window_seconds": 9999,
                "reset_at": 9999999999
            }
        }
        """.data(using: .utf8)!
        assertStandardRealWindows(try decode(jsonHostileLiteralDottedPrimary))

        // 2. Escaped equivalent "rate_limit.primary_window" (with \\u002E)
        let jsonHostileEscapedDottedPrimary = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "rate_limit\\u002Eprimary_window": {
                "used_percent": 99,
                "limit_window_seconds": 9999,
                "reset_at": 9999999999
            }
        }
        """.data(using: .utf8)!
        assertStandardRealWindows(try decode(jsonHostileEscapedDottedPrimary))

        // 3. Literal "rate_limit.secondary_window"
        let jsonHostileLiteralDottedSecondary = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "rate_limit.secondary_window": {
                "used_percent": 99,
                "limit_window_seconds": 9999,
                "reset_at": 9999999999
            }
        }
        """.data(using: .utf8)!
        assertStandardRealWindows(try decode(jsonHostileLiteralDottedSecondary))

        // 4. An empty root key wrapping another rate_limit
        let jsonHostileEmptyRootKeyWrapping = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "": {
                "rate_limit": {
                    "primary_window": {
                        "used_percent": 99,
                        "limit_window_seconds": 9999,
                        "reset_at": 9999999999
                    }
                }
            }
        }
        """.data(using: .utf8)!
        assertStandardRealWindows(try decode(jsonHostileEmptyRootKeyWrapping))

        // 5. Sentinel-looking keys such as "*"
        let jsonHostileSentinelKey = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "*": {
                "rate_limit": {
                    "primary_window": {
                        "used_percent": 99,
                        "limit_window_seconds": 9999,
                        "reset_at": 9999999999
                    }
                }
            }
        }
        """.data(using: .utf8)!
        assertStandardRealWindows(try decode(jsonHostileSentinelKey))

        // 6. Nested versions inside ignored objects and arrays
        let jsonHostileNestedObjectsAndArrays = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "ignored_tree": {
                "rate_limit": {
                    "primary_window": {
                        "used_percent": 99,
                        "limit_window_seconds": 9999,
                        "reset_at": 9999999999
                    }
                },
                "array_nesting": [
                    {
                        "rate_limit": {
                            "primary_window": {
                                "used_percent": 99,
                                "limit_window_seconds": 9999,
                                "reset_at": 9999999999
                            }
                        }
                    },
                    [
                        {
                            "rate_limit.primary_window": {
                                "used_percent": 99
                            }
                        }
                    ]
                ]
            }
        }
        """.data(using: .utf8)!
        assertStandardRealWindows(try decode(jsonHostileNestedObjectsAndArrays))
    }

    func testStringUnescapeBranches() throws {
        // Table of valid escapes in metadata keys that decode without error
        let validEscapeCases: [(name: String, keySnippet: String)] = [
            ("quote", "\\\"key_quote\\\""),
            ("backslash", "key\\\\backslash"),
            ("slash", "key\\/slash"),
            ("backspace", "key\\bbackspace"),
            ("formfeed", "key\\fformfeed"),
            ("newline", "key\\nnewline"),
            ("return", "key\\rreturn"),
            ("tab", "key\\ttab"),
            ("surrogate_pair", "\\uD83D\\uDE00_emoji"),
        ]

        for testCase in validEscapeCases {
            let json = """
            {
                "\(testCase.keySnippet)": "valid_value",
                "rate_limit": {
                    "primary_window": {
                        "used_percent": 74,
                        "limit_window_seconds": 18000,
                        "reset_at": 1787762376
                    },
                    "secondary_window": {
                        "used_percent": 13,
                        "limit_window_seconds": 604800,
                        "reset_at": 1788271928
                    }
                }
            }
            """.data(using: .utf8)!
            let reading = try decode(json)
            XCTAssertEqual(reading.windows.count, 2, "Valid escape case '\(testCase.name)' must decode successfully")
            XCTAssertEqual(reading.windows[0].used.used, 74.0)
        }

        // Table of invalid escapes in keys that must throw invalidPayload
        let invalidEscapeCases: [(name: String, keySnippet: String)] = [
            ("unpaired_high_surrogate", "\\uD83D_unpaired"),
            ("invalid_low_surrogate", "\\uD83D\\u0020_invalid_low"),
            ("unpaired_low_surrogate", "\\uDE00_unpaired_low"),
            ("incomplete_unicode", "\\u123_incomplete"),
            ("malformed_hex", "\\u12G4_malformed"),
            ("invalid_escape_char", "\\x41_invalid_char"),
            ("unterminated_escape", "unterminated_\\"),
        ]

        for testCase in invalidEscapeCases {
            let json = """
            {
                "\(testCase.keySnippet)": "invalid_value",
                "rate_limit": {
                    "primary_window": {
                        "used_percent": 74,
                        "limit_window_seconds": 18000,
                        "reset_at": 1787762376
                    },
                    "secondary_window": {
                        "used_percent": 13,
                        "limit_window_seconds": 604800,
                        "reset_at": 1788271928
                    }
                }
            }
            """.data(using: .utf8)!
            XCTAssertThrowsError(try decode(json), "Invalid escape case '\(testCase.name)' must reject with invalidPayload") { error in
                guard case ReadFailure.invalidPayload = error else {
                    XCTFail("Expected invalidPayload for invalid escape '\(testCase.name)', got \(error)")
                    return
                }
            }
        }
    }

    func testBaseWindowIdentityFollowsDurationAcrossSlots() throws {
        // Standard order: primary 18000 (session), secondary 604800 (weekly)
        let standardPayload = makePayload(primaryDuration: 18000, secondaryDuration: 604800)
        let standardReading = try decode(standardPayload)
        XCTAssertEqual(standardReading.windows.count, 2)
        XCTAssertEqual(standardReading.windows[0].id.rawValue, "codex.primary")
        XCTAssertEqual(standardReading.windows[0].period, .session)
        XCTAssertEqual(standardReading.windows[1].id.rawValue, "codex.secondary")
        XCTAssertEqual(standardReading.windows[1].period, .weekly)

        // Swapped durations: primary has 604800, secondary has 18000
        let swappedPayload = makePayload(
            primaryUsed: 43,
            primaryDuration: 604800,
            primaryResetAt: 1789288398,
            secondaryUsed: 10,
            secondaryDuration: 18000,
            secondaryResetAt: 1788717604
        )
        let swappedReading = try decode(swappedPayload)
        XCTAssertEqual(swappedReading.windows.count, 2)
        // Session before weekly output order
        XCTAssertEqual(swappedReading.windows[0].id.rawValue, "codex.primary")
        XCTAssertEqual(swappedReading.windows[0].period, .session)
        XCTAssertEqual(swappedReading.windows[0].used.used, 10.0)
        XCTAssertEqual(swappedReading.windows[0].resetsAt, Date(timeIntervalSince1970: 1788717604))
        XCTAssertEqual(swappedReading.windows[1].id.rawValue, "codex.secondary")
        XCTAssertEqual(swappedReading.windows[1].period, .weekly)
        XCTAssertEqual(swappedReading.windows[1].used.used, 43.0)
        XCTAssertEqual(swappedReading.windows[1].resetsAt, Date(timeIntervalSince1970: 1789288398))

        // Single window in secondary slot: 18000 duration -> codex.primary
        let secondarySessionPayload = """
        {
            "rate_limit": {
                "primary_window": null,
                "secondary_window": {
                    "used_percent": 25,
                    "limit_window_seconds": 18000,
                    "reset_at": 1788717604
                }
            }
        }
        """.data(using: .utf8)!
        let secSessionReading = try decode(secondarySessionPayload)
        XCTAssertEqual(secSessionReading.windows.count, 1)
        XCTAssertEqual(secSessionReading.windows[0].id.rawValue, "codex.primary")
        XCTAssertEqual(secSessionReading.windows[0].period, .session)
        XCTAssertEqual(secSessionReading.windows[0].used.used, 25.0)

        // Duplicate duration in base rate_limit (e.g. both 18000)
        let dupDurationPayload = makePayload(primaryDuration: 18000, secondaryDuration: 18000)
        XCTAssertThrowsError(try decode(dupDurationPayload)) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected unsupportedPayload for duplicate duration in base rate_limit, got \(error)")
                return
            }
        }

        // Unsupported duration in base rate_limit (e.g. 3600)
        let unsuppDurationPayload = makePayload(primaryDuration: 3600, secondaryDuration: 604800)
        XCTAssertThrowsError(try decode(unsuppDurationPayload)) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected unsupportedPayload for unsupported duration in base rate_limit, got \(error)")
                return
            }
        }
    }

    // MARK: - 6. Account Scope Validation

    func testResponseAccountMismatchRejectsWithoutIdentifierLeak() throws {
        let expectedSecret = SecretString("account-expected-12345")
        let expectedFingerprint = CredentialFingerprint(of: expectedSecret)

        // Matching account ID succeeds
        let matchingPayload = makePayload(accountId: "account-expected-12345")
        let reading = try decode(matchingPayload, expectedAccountScope: expectedFingerprint)
        XCTAssertEqual(reading.windows.count, 2)

        // Mismatched account ID rejects with sanitized error that does not leak identifiers
        let mismatchedPayload = makePayload(accountId: "account-other-99999")
        XCTAssertThrowsError(try decode(mismatchedPayload, expectedAccountScope: expectedFingerprint)) { error in
            guard case let ReadFailure.invalidPayload(message) = error else {
                XCTFail("Expected invalidPayload for account mismatch, got \(error)")
                return
            }
            XCTAssertFalse(message.contains("account-expected-12345"))
            XCTAssertFalse(message.contains("account-other-99999"))
        }

        // Non-string account ID rejects
        let numberAccountPayload = makePayload(accountId: 12345)
        XCTAssertThrowsError(try decode(numberAccountPayload, expectedAccountScope: expectedFingerprint)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for non-string account_id, got \(error)")
                return
            }
        }

        // Duplicate account_id rejects
        let duplicateAccountJson = """
        {
            "account_id": "acc-1",
            "account_id": "acc-2",
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(duplicateAccountJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for duplicate account_id, got \(error)")
                return
            }
        }
    }

    // MARK: - 7. Presentation Fields & Identity Immutability

    func testPresentationFieldsCannotChangeWindowOrPoolIdentity() throws {
        let testMatrices: [(plan: String?, email: String?, userId: String?, accountId: String?)] = [
            ("pro", "usr@test.invalid", "u1", "a1"),
            ("team", "admin@corp.invalid", "u2", "a2"),
            ("enterprise", nil, nil, "a3"),
            ("custom_tier_unknown", "dev@open.invalid", "u4", nil),
            (nil, "anon@invalid.local", nil, nil),
        ]

        for matrix in testMatrices {
            let payload = makePayload(
                accountId: matrix.accountId,
                userId: matrix.userId,
                email: matrix.email,
                planType: matrix.plan
            )
            let scope = matrix.accountId != nil
                ? CredentialFingerprint(of: SecretString(matrix.accountId!))
                : defaultScope
            let reading = try decode(payload, expectedAccountScope: scope)

            XCTAssertEqual(reading.pools.count, 1)
            XCTAssertEqual(reading.pools[0].pool.rawValue, "codex.subscription")
            XCTAssertEqual(reading.pools[0].displayName, "Codex subscription")
            XCTAssertEqual(reading.windows.count, 2)
            XCTAssertEqual(reading.windows[0].id.rawValue, "codex.primary")
            XCTAssertEqual(reading.windows[1].id.rawValue, "codex.secondary")
        }

        // Additional varied presentation envelopes and metadata payloads
        let extraMetadataJson = """
        {
            "plan_type": "enterprise_custom",
            "email": "lead@company.invalid",
            "user_id": "usr_998877",
            "account_id": "acc_334455",
            "organization_name": "Acme Corp",
            "subscription_tier": "VIP",
            "credits": {
                "has_credits": true,
                "balance": "99999.0000000000",
                "unlimited": true
            },
            "rate_limit": {
                "primary_window": {
                    "used_percent": 50,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 25,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!

        let metadataScope = CredentialFingerprint(of: SecretString("acc_334455"))
        let metadataReading = try decode(extraMetadataJson, expectedAccountScope: metadataScope)
        XCTAssertEqual(metadataReading.pools.count, 1)
        XCTAssertEqual(metadataReading.pools[0].pool.rawValue, "codex.subscription")
        XCTAssertEqual(metadataReading.windows.count, 2)
        XCTAssertEqual(metadataReading.windows[0].id.rawValue, "codex.primary")
        XCTAssertEqual(metadataReading.windows[1].id.rawValue, "codex.secondary")
    }

    func testCapturedCreditsBalancePublishesDecimalString() throws {
        // Raw fixture check: credits.balance is a JSON string
        let json = try JSONSerialization.jsonObject(with: fixtureData) as! [String: Any]
        let credits = json["credits"] as! [String: Any]
        let balance = credits["balance"]
        XCTAssertTrue(balance is String, "credits.balance must be a JSON string")
        XCTAssertEqual(balance as? String, "437.2857137500")

        // ProviderReading publishes credits
        let expectedFixtureScope = CredentialFingerprint(of: SecretString("acc_synthetic_test_account_0001"))
        let reading = try decode(fixtureData, expectedAccountScope: expectedFixtureScope)
        XCTAssertEqual(reading.windows.count, 2)
        XCTAssertEqual(reading.pools.count, 1)
        XCTAssertEqual(reading.credits, .balance("437.2857137500"))
    }

    func testCreditsWithoutHasCreditsRejects() throws {
        let json = """
        {
            "account_id": "acc-test",
            "credits": {
                "balance": "99999.0000000000",
                "unlimited": true
            },
            "rate_limit": {
                "primary_window": {
                    "used_percent": 50,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 25,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        let scope = CredentialFingerprint(of: SecretString("acc-test"))
        XCTAssertThrowsError(try decode(json, expectedAccountScope: scope)) { error in
            guard case ReadFailure.invalidPayload(let msg) = error else {
                return XCTFail("Expected invalidPayload but got \(error)")
            }
            XCTAssertEqual(msg, "Invalid credits.has_credits")
        }
    }

    func testCreditsDesign2TableRows() throws {
        let scope = CredentialFingerprint(of: SecretString("acc-test"))

        // Row 1: has_credits: true, unlimited: false, valid balance
        let row1Payload = makePayload(credits: [
            "has_credits": true,
            "unlimited": false,
            "balance": "514.4048152500"
        ])
        let reading1 = try decode(row1Payload, expectedAccountScope: scope)
        XCTAssertEqual(reading1.credits, .balance("514.4048152500"))

        // Row 2: has_credits: true, unlimited: false, balance absent
        let row2Payload = makePayload(credits: [
            "has_credits": true,
            "unlimited": false
        ])
        let reading2 = try decode(row2Payload, expectedAccountScope: scope)
        XCTAssertEqual(reading2.credits, .notReported)

        // Row 2b: has_credits: true, unlimited: false, balance null
        let row2bPayload = makePayload(credits: [
            "has_credits": true,
            "unlimited": false,
            "balance": NSNull()
        ])
        let reading2b = try decode(row2bPayload, expectedAccountScope: scope)
        XCTAssertEqual(reading2b.credits, .notReported)

        // Row 3a: unlimited: true, has_credits: true, balance present
        let row3aPayload = makePayload(credits: [
            "has_credits": true,
            "unlimited": true,
            "balance": "100.0"
        ])
        let reading3a = try decode(row3aPayload, expectedAccountScope: scope)
        XCTAssertEqual(reading3a.credits, .unlimited)

        // Row 3b: unlimited: true, has_credits: false, balance absent
        let row3bPayload = makePayload(credits: [
            "has_credits": false,
            "unlimited": true
        ])
        let reading3b = try decode(row3bPayload, expectedAccountScope: scope)
        XCTAssertEqual(reading3b.credits, .unlimited)

        // Row 4: has_credits: false, unlimited: false
        let row4Payload = makePayload(credits: [
            "has_credits": false,
            "unlimited": false
        ])
        let reading4 = try decode(row4Payload, expectedAccountScope: scope)
        XCTAssertEqual(reading4.credits, CreditBalance.noCredits)
    }

    func testCreditsRejections() throws {
        let scope = CredentialFingerprint(of: SecretString("acc-test"))

        func assertRejects(credits: Any, expectedMsg: String) {
            let payload = makePayload(credits: credits)
            XCTAssertThrowsError(try decode(payload, expectedAccountScope: scope)) { error in
                guard case ReadFailure.invalidPayload(let msg) = error else {
                    return XCTFail("Expected invalidPayload(\(expectedMsg)) but got \(error)")
                }
                XCTAssertEqual(msg, expectedMsg)
            }
        }

        // credits not an object
        assertRejects(credits: "invalid", expectedMsg: "Invalid credits object")
        assertRejects(credits: 123, expectedMsg: "Invalid credits object")

        // has_credits missing
        assertRejects(credits: ["unlimited": false, "balance": "100"], expectedMsg: "Invalid credits.has_credits")

        // unlimited missing
        assertRejects(credits: ["has_credits": true, "balance": "100"], expectedMsg: "Invalid credits.unlimited")

        // has_credits a number (1)
        assertRejects(credits: ["has_credits": 1, "unlimited": false, "balance": "100"], expectedMsg: "Invalid credits.has_credits")

        // overage_limit_reached a string
        assertRejects(credits: ["has_credits": true, "unlimited": false, "overage_limit_reached": "true", "balance": "100"], expectedMsg: "Invalid credits.overage_limit_reached")

        // balance a JSON number
        assertRejects(credits: ["has_credits": true, "unlimited": false, "balance": 100.0], expectedMsg: "Invalid credits.balance")

        // balance not matching grammar
        assertRejects(credits: ["has_credits": true, "unlimited": false, "balance": "-1.0"], expectedMsg: "Invalid credits.balance")
        assertRejects(credits: ["has_credits": true, "unlimited": false, "balance": "1e3"], expectedMsg: "Invalid credits.balance")
        assertRejects(credits: ["has_credits": true, "unlimited": false, "balance": " 1"], expectedMsg: "Invalid credits.balance")
        assertRejects(credits: ["has_credits": true, "unlimited": false, "balance": ""], expectedMsg: "Invalid credits.balance")
        assertRejects(credits: ["has_credits": true, "unlimited": false, "balance": "514\u{301}.40"], expectedMsg: "Invalid credits.balance")
        assertRejects(credits: ["has_credits": true, "unlimited": false, "balance": "\u{FF11}"], expectedMsg: "Invalid credits.balance")

        // 33-character digit string
        let longBalance = String(repeating: "1", count: 33)
        assertRejects(credits: ["has_credits": true, "unlimited": false, "balance": longBalance], expectedMsg: "Invalid credits.balance")
    }

    func testCreditsNullAccepted() throws {
        let scope = CredentialFingerprint(of: SecretString("acc-test"))
        let payload = makePayload(credits: NSNull())
        let reading = try decode(payload, expectedAccountScope: scope)
        XCTAssertNil(reading.credits)
    }

    func testCreditsOverageLimitReachedNullDecodes() throws {
        let scope = CredentialFingerprint(of: SecretString("acc-test"))
        let payload = makePayload(credits: [
            "has_credits": true,
            "unlimited": false,
            "overage_limit_reached": NSNull(),
            "balance": "514.4048152500"
        ])
        let reading = try decode(payload, expectedAccountScope: scope)
        XCTAssertEqual(reading.credits, .balance("514.4048152500"))
    }

    func testCreditsDuplicateKeysRejection() throws {
        let scope = CredentialFingerprint(of: SecretString("acc-test"))

        // Duplicate balance key in raw bytes
        let duplicateBalanceJson = """
        {
            "account_id": "acc-test",
            "credits": {
                "has_credits": true,
                "unlimited": false,
                "balance": "100",
                "balance": "200"
            },
            "rate_limit": {
                "primary_window": {
                    "used_percent": 50,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 25,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(duplicateBalanceJson, expectedAccountScope: scope)) { error in
            guard case ReadFailure.invalidPayload(let msg) = error else {
                return XCTFail("Expected duplicate key error but got \(error)")
            }
            XCTAssertEqual(msg, "Duplicate key in JSON object")
        }

        // Two credits keys at root
        let twoCreditsKeysJson = """
        {
            "account_id": "acc-test",
            "credits": {
                "has_credits": true,
                "unlimited": false,
                "balance": "100"
            },
            "credits": {
                "has_credits": true,
                "unlimited": false,
                "balance": "200"
            },
            "rate_limit": {
                "primary_window": {
                    "used_percent": 50,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 25,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(twoCreditsKeysJson, expectedAccountScope: scope)) { error in
            guard case ReadFailure.invalidPayload(let msg) = error else {
                return XCTFail("Expected duplicate key error but got \(error)")
            }
            XCTAssertEqual(msg, "Duplicate key in JSON object")
        }
    }

    // MARK: - 8. Status Flags Non-Gating Invariant

    func testLimitReachedTrueAtOneHundredPercentStillDecodesWithExactReset() throws {
        let exhaustedPayload = makePayload(
            primaryUsed: 100,
            primaryResetAt: 1787762376,
            secondaryUsed: 100,
            secondaryResetAt: 1788271928,
            allowed: false,
            limitReached: true
        )

        let reading = try decode(exhaustedPayload)
        XCTAssertEqual(reading.windows.count, 2)
        XCTAssertEqual(reading.windows[0].used.used, 100.0)
        XCTAssertEqual(reading.windows[0].resetsAt, Date(timeIntervalSince1970: 1787762376))
        XCTAssertEqual(reading.windows[1].used.used, 100.0)
        XCTAssertEqual(reading.windows[1].resetsAt, Date(timeIntervalSince1970: 1788271928))
    }

    func testAllowedFalseCannotInvalidateStructurallyValidWindows() throws {
        let notAllowedPayload = makePayload(
            primaryUsed: 74,
            secondaryUsed: 13,
            allowed: false,
            limitReached: false
        )

        let reading = try decode(notAllowedPayload)
        XCTAssertEqual(reading.windows.count, 2)
        XCTAssertEqual(reading.windows[0].used.used, 74.0)
        XCTAssertEqual(reading.windows[1].used.used, 13.0)
    }

    func testStatusFlagValuesAbsenceOrMalformedShapeNeverGateWindowDecode() throws {
        // Absent flags
        let absentPayload = makePayload(allowed: nil, limitReached: nil)
        let absentReading = try decode(absentPayload)
        XCTAssertEqual(absentReading.windows.count, 2)

        // Null flags
        let nullPayload = makePayload(allowed: NSNull(), limitReached: NSNull())
        let nullReading = try decode(nullPayload)
        XCTAssertEqual(nullReading.windows.count, 2)

        // Malformed flag values (string / number instead of boolean)
        let malformedFlagsPayload = makePayload(allowed: "yes", limitReached: 123)
        let malformedReading = try decode(malformedFlagsPayload)
        XCTAssertEqual(malformedReading.windows.count, 2)
    }

    // MARK: - 9. Extension Boundaries & Additional Limits

    func testNullAndEmptyAdditionalRateLimitsAreEquivalentAbsence() throws {
        // null
        let nullPayload = makePayload(additionalRateLimits: NSNull())
        let nullReading = try decode(nullPayload)
        XCTAssertEqual(nullReading.windows.count, 2)

        // empty array []
        let emptyPayload = makePayload(additionalRateLimits: [] as [Any])
        let emptyReading = try decode(emptyPayload)
        XCTAssertEqual(emptyReading.windows.count, 2)

        // absent
        let absentPayload = makePayload(additionalRateLimits: nil)
        let absentReading = try decode(absentPayload)
        XCTAssertEqual(absentReading.windows.count, 2)
    }

    func testNonNullCodeReviewRateLimitIsUnsupportedUntilCaptured() throws {
        // Dictionary
        let dictPayload = makePayload(codeReviewRateLimit: ["enabled": true])
        XCTAssertThrowsError(try decode(dictPayload)) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected unsupportedPayload for non-null code_review_rate_limit, got \(error)")
                return
            }
        }

        // String
        let stringPayload = makePayload(codeReviewRateLimit: "active")
        XCTAssertThrowsError(try decode(stringPayload)) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected unsupportedPayload for string code_review_rate_limit, got \(error)")
                return
            }
        }

        // Null succeeds
        let nullPayload = makePayload(codeReviewRateLimit: NSNull())
        let nullReading = try decode(nullPayload)
        XCTAssertEqual(nullReading.windows.count, 2)
    }

    func testAdditionalRateLimitBucketToleratesNormalModelSlug() throws {
        // Regression: the live payload gained `normal_model_slug` on 2026-09-05 and the bucket
        // allow-list rejected the whole read, so the Codex row went blank rather than degrading.
        var bucket = makeAdditionalBucket(
            meteredFeature: "base_model_inference",
            limitName: "gpt-reserve",
            used: 0,
            duration: 604800,
            resetAt: 1788271928,
            resetAfterSeconds: 604800
        )
        bucket["normal_model_slug"] = "gpt-5.4-codex"

        let reading = try decode(makePayload(additionalRateLimits: [bucket]))
        XCTAssertEqual(reading.windows.count, 3)
        XCTAssertEqual(reading.pools.count, 2)
    }

    func testKnownAdditionalRateLimitDecodesIntoBaseModelInferencePoolAndWeeklyWindow() throws {
        // With limit_name
        let bucketWithName = makeAdditionalBucket(
            meteredFeature: "base_model_inference",
            limitName: "gpt-reserve",
            used: 0,
            duration: 604800,
            resetAt: 1788271928,
            resetAfterSeconds: 604800
        )
        let readingWithName = try decode(makePayload(additionalRateLimits: [bucketWithName]))

        XCTAssertEqual(readingWithName.windows.count, 3)
        XCTAssertEqual(readingWithName.pools.count, 2)

        let pool0 = readingWithName.pools[0]
        XCTAssertEqual(pool0.pool.rawValue, "codex.subscription")
        XCTAssertEqual(pool0.displayName, "Codex subscription")

        let pool1 = readingWithName.pools[1]
        XCTAssertEqual(pool1.pool.rawValue, "codex.base-model-inference")
        XCTAssertEqual(pool1.displayName, "gpt-reserve")

        let primary = try XCTUnwrap(readingWithName.windows.first { $0.id.rawValue == "codex.primary" })
        XCTAssertEqual(primary.pool.rawValue, "codex.subscription")
        XCTAssertEqual(primary.period, .session)
        XCTAssertEqual(primary.displayLabel, "5h")
        XCTAssertEqual(primary.used.used, 74.0)
        XCTAssertEqual(primary.resetsAt, Date(timeIntervalSince1970: 1787762376))
        XCTAssertEqual(primary.semantics, .fixedBoundary)

        let secondary = try XCTUnwrap(readingWithName.windows.first { $0.id.rawValue == "codex.secondary" })
        XCTAssertEqual(secondary.pool.rawValue, "codex.subscription")
        XCTAssertEqual(secondary.period, .weekly)
        XCTAssertEqual(secondary.displayLabel, "7d")
        XCTAssertEqual(secondary.used.used, 13.0)
        XCTAssertEqual(secondary.resetsAt, Date(timeIntervalSince1970: 1788271928))
        XCTAssertEqual(secondary.semantics, .fixedBoundary)

        let additional = try XCTUnwrap(readingWithName.windows.first { $0.id.rawValue == "codex.base-model-inference.weekly" })
        XCTAssertEqual(additional.pool.rawValue, "codex.base-model-inference")
        XCTAssertEqual(additional.period, .weekly)
        XCTAssertEqual(additional.displayLabel, "7d")
        XCTAssertEqual(additional.used.used, 0.0)
        XCTAssertEqual(additional.resetsAt, Date(timeIntervalSince1970: 1788271928))
        // Unused: 0% with reset_after_seconds equal to its length, so it rolls while idle (D1, 14 Dec 2026).
        XCTAssertEqual(additional.semantics, .idleRolling)

        // Without limit_name (falls back to "Codex base-model inference")
        let bucketWithoutName = makeAdditionalBucket(
            meteredFeature: "base_model_inference",
            limitName: nil,
            used: 0,
            duration: 604800,
            resetAt: 1788271928
        )
        let readingWithoutName = try decode(makePayload(additionalRateLimits: [bucketWithoutName]))
        XCTAssertEqual(readingWithoutName.pools[1].displayName, "Codex base-model inference")
    }

    func testBaseModelInferenceBucketAcceptsKnownMeteredFeatureVariantsAndDisplayNameFallback() throws {
        // Snake case metered_feature accepted
        let snakeBucket = makeAdditionalBucket(meteredFeature: "base_model_inference", limitName: "gpt-reserve")
        let snakeReading = try decode(makePayload(additionalRateLimits: [snakeBucket]))
        XCTAssertEqual(snakeReading.windows.count, 3)

        // Hyphenated metered_feature accepted
        let hyphenBucket = makeAdditionalBucket(meteredFeature: "base-model-inference", limitName: "gpt-reserve")
        let hyphenReading = try decode(makePayload(additionalRateLimits: [hyphenBucket]))
        XCTAssertEqual(hyphenReading.windows.count, 3)

        // Non-alias spellings do not normalize to legacy base-model-inference; they become codex.extra.<hash> pools
        let dotBucket = makeAdditionalBucket(meteredFeature: "BASE.MODEL.INFERENCE", limitName: "gpt-reserve")
        let dotReading = try decode(makePayload(additionalRateLimits: [dotBucket]))
        XCTAssertTrue(dotReading.pools.contains { $0.pool.rawValue.starts(with: "codex.extra.") })

        let mixedBucket = makeAdditionalBucket(meteredFeature: "Base_Model__Inference", limitName: "gpt-reserve")
        let mixedReading = try decode(makePayload(additionalRateLimits: [mixedBucket]))
        XCTAssertTrue(mixedReading.pools.contains { $0.pool.rawValue.starts(with: "codex.extra.") })

        // Whitespace, newline, and control characters reject as invalidPayload
        let spaceBucket = makeAdditionalBucket(meteredFeature: " base model inference ", limitName: "gpt-reserve")
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [spaceBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for spaces around metered_feature, got \(error)")
                return
            }
        }

        let newlineBucket = makeAdditionalBucket(meteredFeature: "base\nmodel", limitName: "gpt-reserve")
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [newlineBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for newline in metered_feature, got \(error)")
                return
            }
        }

        let controlBucket = makeAdditionalBucket(meteredFeature: "base\u{0007}model", limitName: "gpt-reserve")
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [controlBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for control character in metered_feature, got \(error)")
                return
            }
        }

        let emptyFeatureBucket = makeAdditionalBucket(meteredFeature: "", limitName: "gpt-reserve")
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [emptyFeatureBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for empty metered_feature, got \(error)")
                return
            }
        }

        // limit_name empty string falls back to default displayName
        let emptyNameBucket = makeAdditionalBucket(meteredFeature: "base_model_inference", limitName: "")
        let emptyNameReading = try decode(makePayload(additionalRateLimits: [emptyNameBucket]))
        XCTAssertEqual(emptyNameReading.pools[1].displayName, "Codex base-model inference")

        // Custom limit_name is used verbatim
        let customNameBucket = makeAdditionalBucket(meteredFeature: "base_model_inference", limitName: "Custom Model Tier")
        let customNameReading = try decode(makePayload(additionalRateLimits: [customNameBucket]))
        XCTAssertEqual(customNameReading.pools[1].displayName, "Custom Model Tier")
    }

    func testBaseModelInferenceWindowSlotTolerance() throws {
        // Slot in primary_window accepted
        let primaryBucket = makeAdditionalBucket(windowSlot: "primary_window")
        let primaryReading = try decode(makePayload(additionalRateLimits: [primaryBucket]))
        XCTAssertEqual(primaryReading.windows.count, 3)
        let primaryWin = try XCTUnwrap(primaryReading.windows.first { $0.id.rawValue == "codex.base-model-inference.weekly" })
        XCTAssertEqual(primaryWin.period, .weekly)
        XCTAssertEqual(primaryWin.displayLabel, "7d")

        // Slot in secondary_window accepted
        let secondaryBucket = makeAdditionalBucket(windowSlot: "secondary_window")
        let secondaryReading = try decode(makePayload(additionalRateLimits: [secondaryBucket]))
        XCTAssertEqual(secondaryReading.windows.count, 3)
        let secondaryWin = try XCTUnwrap(secondaryReading.windows.first { $0.id.rawValue == "codex.base-model-inference.weekly" })
        XCTAssertEqual(secondaryWin.period, .weekly)
        XCTAssertEqual(secondaryWin.displayLabel, "7d")

        // Both primary_window and secondary_window present is rejected as unsupportedPayload
        let bothBucket = makeAdditionalBucket(windowSlot: "both")
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [bothBucket]))) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected unsupportedPayload when both window slots are populated, got \(error)")
                return
            }
        }

        // Neither primary_window nor secondary_window present is rejected as invalidPayload
        let neitherBucket = makeAdditionalBucket(windowSlot: "neither")
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [neitherBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload when neither window slot is populated, got \(error)")
                return
            }
        }

        // Unknown or extra key in rate_limit (such as tertiary_window) is rejected as unsupportedPayload
        let rawTertiaryJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "additional_rate_limits": [
                {
                    "metered_feature": "base_model_inference",
                    "rate_limit": {
                        "primary_window": {
                            "used_percent": 10,
                            "limit_window_seconds": 604800,
                            "reset_at": 1788902641
                        },
                        "tertiary_window": {
                            "used_percent": 100,
                            "limit_window_seconds": 604800,
                            "reset_at": 1788902641
                        }
                    }
                }
            ]
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawTertiaryJson)) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected unsupportedPayload for rate_limit with unrecognised tertiary_window, got \(error)")
                return
            }
        }

        let extraKeyBucket: [String: Any] = [
            "metered_feature": "base_model_inference",
            "rate_limit": [
                "primary_window": [
                    "used_percent": 10,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788902641
                ],
                "unknown_sibling": [
                    "used_percent": 100
                ]
            ]
        ]
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [extraKeyBucket]))) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected unsupportedPayload for unknown_sibling in additional rate_limit, got \(error)")
                return
            }
        }
    }

    func testBaseModelInferenceWindowNumericsAndValidation() throws {
        // Finite fractional used_percent
        let fracBucket = makeAdditionalBucket(used: 25.5)
        let fracReading = try decode(makePayload(additionalRateLimits: [fracBucket]))
        let fracWin = try XCTUnwrap(fracReading.windows.first { $0.id.rawValue == "codex.base-model-inference.weekly" })
        XCTAssertEqual(fracWin.used.used, 25.5)

        // 100% used
        let fullBucket = makeAdditionalBucket(used: 100)
        let fullReading = try decode(makePayload(additionalRateLimits: [fullBucket]))
        let fullWin = try XCTUnwrap(fullReading.windows.first { $0.id.rawValue == "codex.base-model-inference.weekly" })
        XCTAssertEqual(fullWin.used.used, 100.0)

        // Boolean used_percent rejects
        let boolUsedBucket = makeAdditionalBucket(used: true)
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [boolUsedBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for boolean used_percent in additional window, got \(error)")
                return
            }
        }

        // Out of range used_percent rejects
        let outOfRangeBucket = makeAdditionalBucket(used: 100.5)
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [outOfRangeBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for >100 used_percent in additional window, got \(error)")
                return
            }
        }

        let negativeUsedBucket = makeAdditionalBucket(used: -1.0)
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [negativeUsedBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for negative used_percent in additional window, got \(error)")
                return
            }
        }

        // String used_percent rejects
        let strUsedBucket = makeAdditionalBucket(used: "0")
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [strUsedBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for string used_percent in additional window, got \(error)")
                return
            }
        }

        // Fractional duration in raw JSON primary_window rejects
        let rawFracDurationPrimaryJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "additional_rate_limits": [
                {
                    "metered_feature": "base_model_inference",
                    "rate_limit": {
                        "primary_window": {
                            "used_percent": 0,
                            "limit_window_seconds": 604800.5,
                            "reset_at": 1788271928
                        }
                    }
                }
            ]
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawFracDurationPrimaryJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for fractional duration in additional primary_window, got \(error)")
                return
            }
        }

        // Fractional duration in raw JSON secondary_window rejects
        let rawFracDurationSecondaryJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "additional_rate_limits": [
                {
                    "metered_feature": "base_model_inference",
                    "rate_limit": {
                        "secondary_window": {
                            "used_percent": 0,
                            "limit_window_seconds": 604800.5,
                            "reset_at": 1788271928
                        }
                    }
                }
            ]
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawFracDurationSecondaryJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for fractional duration in additional secondary_window, got \(error)")
                return
            }
        }

        // Wrong duration in primary_window rejects as unsupportedPayload
        let wrongDurationPrimaryBucket = makeAdditionalBucket(duration: 3600, windowSlot: "primary_window")
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [wrongDurationPrimaryBucket]))) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected unsupportedPayload for wrong duration in additional primary_window, got \(error)")
                return
            }
        }

        // Wrong duration in secondary_window rejects as unsupportedPayload
        let wrongDurationSecondaryBucket = makeAdditionalBucket(duration: 3600, windowSlot: "secondary_window")
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [wrongDurationSecondaryBucket]))) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected unsupportedPayload for wrong duration in additional secondary_window, got \(error)")
                return
            }
        }

        // Fractional reset_at in raw JSON rejects
        let rawFracResetJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "additional_rate_limits": [
                {
                    "metered_feature": "base_model_inference",
                    "rate_limit": {
                        "primary_window": {
                            "used_percent": 0,
                            "limit_window_seconds": 604800,
                            "reset_at": 1788271928.5
                        }
                    }
                }
            ]
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawFracResetJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for fractional reset_at in additional window, got \(error)")
                return
            }
        }

        // Negative reset_at rejects
        let negResetBucket = makeAdditionalBucket(resetAt: -1)
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [negResetBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for negative reset_at in additional window, got \(error)")
                return
            }
        }

        // Conflicting reset_after_seconds is ignored
        let conflictBucket = makeAdditionalBucket(resetAt: 1788271928, resetAfterSeconds: 999999)
        let conflictReading = try decode(makePayload(additionalRateLimits: [conflictBucket]))
        let conflictWin = try XCTUnwrap(conflictReading.windows.first { $0.id.rawValue == "codex.base-model-inference.weekly" })
        XCTAssertEqual(conflictWin.resetsAt, Date(timeIntervalSince1970: 1788271928))
    }

    func testUnknownFeatureKeepsStableIdentity() throws {
        // Unknown metered_feature decodes into deterministic codex.extra.<hash> pool & window IDs
        let unknownFeatureBucket = makeAdditionalBucket(meteredFeature: "advanced_reasoning", limitName: "gpt-reserve")
        let reading1 = try decode(makePayload(additionalRateLimits: [unknownFeatureBucket]))
        let pool1 = try XCTUnwrap(reading1.pools.first { $0.pool.rawValue.starts(with: "codex.extra.") })
        XCTAssertEqual(pool1.displayName, "gpt-reserve")
        let win1 = try XCTUnwrap(reading1.windows.first { $0.pool == pool1.pool })
        XCTAssertEqual(win1.id.rawValue, "\(pool1.pool.rawValue).weekly")

        // Renamed label keeps the exact same pool and window identities
        let renamedBucket = makeAdditionalBucket(meteredFeature: "advanced_reasoning", limitName: "Super Reasoning")
        let reading2 = try decode(makePayload(additionalRateLimits: [renamedBucket]))
        let pool2 = try XCTUnwrap(reading2.pools.first { $0.pool == pool1.pool })
        XCTAssertEqual(pool2.displayName, "Super Reasoning")
        let win2 = try XCTUnwrap(reading2.windows.first { $0.id == win1.id })
        XCTAssertEqual(win2.pool, pool1.pool)

        // Unknown / changing plan_type keeps the exact same pool and window identities
        let changedPlanPayload = makePayload(
            additionalRateLimits: [unknownFeatureBucket],
            planType: "unknown_future_plan"
        )
        let reading3 = try decode(changedPlanPayload)
        let pool3 = try XCTUnwrap(reading3.pools.first { $0.pool == pool1.pool })
        XCTAssertEqual(pool3.displayName, "gpt-reserve")
        XCTAssertTrue(reading3.windows.contains { $0.id == win1.id })

        // Missing / null label falls back to sanitized feature string
        let noLabelBucket = makeAdditionalBucket(meteredFeature: "advanced_reasoning", limitName: nil)
        let reading4 = try decode(makePayload(additionalRateLimits: [noLabelBucket]))
        let pool4 = try XCTUnwrap(reading4.pools.first { $0.pool == pool1.pool })
        XCTAssertEqual(pool4.displayName, "advanced_reasoning")
    }

    func testAdditionalEntriesKeepExactNumericsWhenReordered() throws {
        let bucketA = makeAdditionalBucket(
            meteredFeature: "code_search",
            limitName: "Code Search",
            used: 15,
            duration: 604800,
            resetAt: 1788271928,
            windowSlot: "primary_window"
        )
        let bucketB = makeAdditionalBucket(
            meteredFeature: "live_search",
            limitName: "Live Search",
            used: 82,
            duration: 18000,
            resetAt: 1788717604,
            windowSlot: "primary_window"
        )

        // Forward order: [bucketA, bucketB]
        let readingForward = try decode(makePayload(additionalRateLimits: [bucketA, bucketB]))
        let winAForward = try XCTUnwrap(readingForward.windows.first { $0.pool.rawValue.contains("codex.extra.") && $0.period == .weekly })
        XCTAssertEqual(winAForward.used.used, 15.0)
        XCTAssertEqual(winAForward.resetsAt, Date(timeIntervalSince1970: 1788271928))
        XCTAssertEqual(winAForward.displayLabel, "7d")

        let winBForward = try XCTUnwrap(readingForward.windows.first { $0.pool.rawValue.contains("codex.extra.") && $0.period == .session })
        XCTAssertEqual(winBForward.used.used, 82.0)
        XCTAssertEqual(winBForward.resetsAt, Date(timeIntervalSince1970: 1788717604))
        XCTAssertEqual(winBForward.displayLabel, "5h")

        // Reversed order: [bucketB, bucketA]
        let readingReversed = try decode(makePayload(additionalRateLimits: [bucketB, bucketA]))
        let winAReversed = try XCTUnwrap(readingReversed.windows.first { $0.id == winAForward.id })
        XCTAssertEqual(winAReversed.used.used, 15.0)
        XCTAssertEqual(winAReversed.resetsAt, Date(timeIntervalSince1970: 1788271928))
        XCTAssertEqual(winAReversed.displayLabel, "7d")

        let winBReversed = try XCTUnwrap(readingReversed.windows.first { $0.id == winBForward.id })
        XCTAssertEqual(winBReversed.used.used, 82.0)
        XCTAssertEqual(winBReversed.resetsAt, Date(timeIntervalSince1970: 1788717604))
        XCTAssertEqual(winBReversed.displayLabel, "5h")
    }

    func testAdditionalPoolDecodesBothWindowSlots() throws {
        let bothSlotsBucket: [String: Any] = [
            "metered_feature": "spark_premium_request",
            "limit_name": "Spark",
            "rate_limit": [
                "allowed": true,
                "limit_reached": false,
                "primary_window": [
                    "used_percent": 25,
                    "limit_window_seconds": 18000,
                    "reset_at": 1788717604
                ],
                "secondary_window": [
                    "used_percent": 55,
                    "limit_window_seconds": 604800,
                    "reset_at": 1789288390
                ]
            ]
        ]

        let reading = try decode(makePayload(additionalRateLimits: [bothSlotsBucket]))
        let sparkPool = try XCTUnwrap(reading.pools.first { $0.displayName == "Spark" })

        let sparkWindows = reading.windows.filter { $0.pool == sparkPool.pool }
        XCTAssertEqual(sparkWindows.count, 2)

        let sessionWin = try XCTUnwrap(sparkWindows.first { $0.period == .session })
        XCTAssertEqual(sessionWin.id.rawValue, "\(sparkPool.pool.rawValue).session")
        XCTAssertEqual(sessionWin.used.used, 25.0)
        XCTAssertEqual(sessionWin.resetsAt, Date(timeIntervalSince1970: 1788717604))
        XCTAssertEqual(sessionWin.displayLabel, "5h")

        let weeklyWin = try XCTUnwrap(sparkWindows.first { $0.period == .weekly })
        XCTAssertEqual(weeklyWin.id.rawValue, "\(sparkPool.pool.rawValue).weekly")
        XCTAssertEqual(weeklyWin.used.used, 55.0)
        XCTAssertEqual(weeklyWin.resetsAt, Date(timeIntervalSince1970: 1789288390))
        XCTAssertEqual(weeklyWin.displayLabel, "7d")
    }

    func testMissingOrMalformedMeteredFeatureRejectsAsInvalid() throws {
        // metered_feature missing entirely
        let missingFeatureBucket = makeAdditionalBucket(meteredFeature: nil, limitName: "gpt-reserve")
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [missingFeatureBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for missing metered_feature, got \(error)")
                return
            }
        }

        // Non-string metered_feature (number)
        let numFeatureBucket = makeAdditionalBucket(meteredFeature: 123)
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [numFeatureBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for numeric metered_feature, got \(error)")
                return
            }
        }

        // Non-string metered_feature (boolean)
        let boolFeatureBucket = makeAdditionalBucket(meteredFeature: true)
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [boolFeatureBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for boolean metered_feature, got \(error)")
                return
            }
        }
    }

    func testSecondAdditionalRateLimitBucketRejectsFailClosedWithNoPartialReading() throws {
        let validBucket = makeAdditionalBucket(meteredFeature: "base_model_inference", limitName: "gpt-reserve")

        // Malformed second bucket: non-dict rate_limit fails closed without returning valid first bucket
        let malformedRateLimit: [String: Any] = [
            "metered_feature": "spark_premium_request",
            "limit_name": "spark",
            "rate_limit": "not_a_dict"
        ]
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [validBucket, malformedRateLimit]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for malformed second bucket, got \(error)")
                return
            }
        }

        // Malformed second bucket: missing required window field (reset_at)
        let missingResetWindow: [String: Any] = [
            "metered_feature": "spark_premium_request",
            "limit_name": "spark",
            "rate_limit": [
                "allowed": true,
                "limit_reached": false,
                "primary_window": [
                    "used_percent": 0,
                    "limit_window_seconds": 604800
                ]
            ]
        ]
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [validBucket, missingResetWindow]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for missing reset_at in second bucket, got \(error)")
                return
            }
        }

        // Duplicate metered_feature rejects
        let duplicateFeatureBucket = makeAdditionalBucket(meteredFeature: "base_model_inference", limitName: "duplicate")
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [validBucket, duplicateFeatureBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for duplicate metered_feature, got \(error)")
                return
            }
        }

        // Legacy alias duplicate (base_model_inference vs base-model-inference) rejects
        let aliasDuplicateBucket = makeAdditionalBucket(meteredFeature: "base-model-inference", limitName: "alias")
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [validBucket, aliasDuplicateBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for alias duplicate feature, got \(error)")
                return
            }
        }

        // Unsupported key in second bucket rate_limit (tertiary_window)
        let tertiaryWindowBucket: [String: Any] = [
            "metered_feature": "spark_premium_request",
            "limit_name": "spark",
            "rate_limit": [
                "allowed": true,
                "limit_reached": false,
                "primary_window": [
                    "used_percent": 0,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                ],
                "tertiary_window": [
                    "used_percent": 0,
                    "limit_window_seconds": 3600,
                    "reset_at": 1788271928
                ]
            ]
        ]
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [validBucket, tertiaryWindowBucket]))) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected unsupportedPayload for tertiary_window in second bucket, got \(error)")
                return
            }
        }
    }

    func testAdditionalRateLimitStructuralFailuresAreInvalidPayload() throws {
        // Element is not a dictionary
        let nonDictPayload = makePayload(additionalRateLimits: ["invalid_element"])
        XCTAssertThrowsError(try decode(nonDictPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for non-dict element in additional_rate_limits, got \(error)")
                return
            }
        }

        // Missing rate_limit in bucket
        let missingRateLimitPayload = makePayload(additionalRateLimits: [
            ["metered_feature": "base_model_inference", "limit_name": "gpt-reserve"]
        ])
        XCTAssertThrowsError(try decode(missingRateLimitPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for missing rate_limit in additional bucket, got \(error)")
                return
            }
        }

        // rate_limit is not a dictionary
        let strRateLimitPayload = makePayload(additionalRateLimits: [
            ["metered_feature": "base_model_inference", "rate_limit": "not_a_dict"]
        ])
        XCTAssertThrowsError(try decode(strRateLimitPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for string rate_limit in additional bucket, got \(error)")
                return
            }
        }

        // Non-string limit_name
        let nonStrNameBucket = makeAdditionalBucket(limitName: true)
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [nonStrNameBucket]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for non-string limit_name, got \(error)")
                return
            }
        }
    }

    func testAdditionalRateLimitExtraKeysRejectAsUnsupported() throws {
        // Unknown unconsumed outer key in bucket dictionary is accepted as harmless metadata
        let extraBucketKey: [String: Any] = [
            "metered_feature": "base_model_inference",
            "limit_name": "gpt-reserve",
            "unknown_bucket_field": "extra",
            "rate_limit": [
                "allowed": true,
                "limit_reached": false,
                "primary_window": [
                    "used_percent": 0,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                ]
            ]
        ]
        let readingWithExtraOuter = try decode(makePayload(additionalRateLimits: [extraBucketKey]))
        XCTAssertEqual(readingWithExtraOuter.windows.count, 3)

        // Unknown key in additional primary_window
        let extraPrimaryWindowKey: [String: Any] = [
            "metered_feature": "base_model_inference",
            "limit_name": "gpt-reserve",
            "rate_limit": [
                "allowed": true,
                "limit_reached": false,
                "primary_window": [
                    "used_percent": 0,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928,
                    "unknown_window_field": 100
                ]
            ]
        ]
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [extraPrimaryWindowKey]))) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected unsupportedPayload for unknown key in additional primary_window, got \(error)")
                return
            }
        }

        // Unknown key in additional secondary_window
        let extraSecondaryWindowKey: [String: Any] = [
            "metered_feature": "base_model_inference",
            "limit_name": "gpt-reserve",
            "rate_limit": [
                "allowed": true,
                "limit_reached": false,
                "secondary_window": [
                    "used_percent": 0,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928,
                    "unknown_window_field": 100
                ]
            ]
        ]
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [extraSecondaryWindowKey]))) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected unsupportedPayload for unknown key in additional secondary_window, got \(error)")
                return
            }
        }

        // Unknown nested quota key in additional rate_limit (tertiary_window)
        let extraRateLimitKey: [String: Any] = [
            "metered_feature": "base_model_inference",
            "limit_name": "gpt-reserve",
            "rate_limit": [
                "allowed": true,
                "limit_reached": false,
                "primary_window": [
                    "used_percent": 0,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                ],
                "tertiary_window": [
                    "used_percent": 0,
                    "limit_window_seconds": 18000,
                    "reset_at": 1788271928
                ]
            ]
        ]
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [extraRateLimitKey]))) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected unsupportedPayload for tertiary_window in additional rate_limit, got \(error)")
                return
            }
        }

        // Exhausted status flags in additional rate_limit are accepted
        let exhaustedBucket = makeAdditionalBucket(
            meteredFeature: "base_model_inference",
            used: 100,
            allowed: false,
            limitReached: true
        )
        let exhaustedReading = try decode(makePayload(additionalRateLimits: [exhaustedBucket]))
        XCTAssertEqual(exhaustedReading.windows.count, 3)
    }

    func testAdditionalRateLimitExactIntegerAndDuplicateKeyScanning() throws {
        // Duplicate metered_feature in additional bucket
        let rawDuplicateFeatureJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "additional_rate_limits": [
                {
                    "metered_feature": "base_model_inference",
                    "metered_feature": "base_model_inference",
                    "rate_limit": {
                        "primary_window": {
                            "used_percent": 0,
                            "limit_window_seconds": 604800,
                            "reset_at": 1788271928
                        }
                    }
                }
            ]
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawDuplicateFeatureJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for duplicate metered_feature, got \(error)")
                return
            }
        }

        // Duplicate primary_window in additional rate_limit
        let rawDuplicatePrimaryJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "additional_rate_limits": [
                {
                    "metered_feature": "base_model_inference",
                    "rate_limit": {
                        "primary_window": {
                            "used_percent": 0,
                            "limit_window_seconds": 604800,
                            "reset_at": 1788271928
                        },
                        "primary_window": {
                            "used_percent": 0,
                            "limit_window_seconds": 604800,
                            "reset_at": 1788271928
                        }
                    }
                }
            ]
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawDuplicatePrimaryJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for duplicate primary_window in additional rate_limit, got \(error)")
                return
            }
        }

        // Duplicate secondary_window in additional rate_limit
        let rawDuplicateSecondaryJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "additional_rate_limits": [
                {
                    "metered_feature": "base_model_inference",
                    "rate_limit": {
                        "secondary_window": {
                            "used_percent": 0,
                            "limit_window_seconds": 604800,
                            "reset_at": 1788271928
                        },
                        "secondary_window": {
                            "used_percent": 0,
                            "limit_window_seconds": 604800,
                            "reset_at": 1788271928
                        }
                    }
                }
            ]
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawDuplicateSecondaryJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for duplicate secondary_window in additional rate_limit, got \(error)")
                return
            }
        }

        // Duplicate limit_window_seconds in additional primary_window
        let rawDuplicateDurationJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "additional_rate_limits": [
                {
                    "metered_feature": "base_model_inference",
                    "rate_limit": {
                        "primary_window": {
                            "used_percent": 0,
                            "limit_window_seconds": 604800,
                            "limit_window_seconds": 604800,
                            "reset_at": 1788271928
                        }
                    }
                }
            ]
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawDuplicateDurationJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for duplicate limit_window_seconds in additional primary_window, got \(error)")
                return
            }
        }

        // Duplicate limit_window_seconds in additional secondary_window
        let rawDuplicateSecondaryDurationJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            },
            "additional_rate_limits": [
                {
                    "metered_feature": "base_model_inference",
                    "rate_limit": {
                        "secondary_window": {
                            "used_percent": 0,
                            "limit_window_seconds": 604800,
                            "limit_window_seconds": 604800,
                            "reset_at": 1788271928
                        }
                    }
                }
            ]
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(rawDuplicateSecondaryDurationJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for duplicate limit_window_seconds in additional secondary_window, got \(error)")
                return
            }
        }
    }

    func testNonArrayAdditionalRateLimitsIsInvalidPayload() throws {
        // String
        let stringPayload = makePayload(additionalRateLimits: "invalid")
        XCTAssertThrowsError(try decode(stringPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for string additional_rate_limits, got \(error)")
                return
            }
        }

        // Dictionary
        let dictPayload = makePayload(additionalRateLimits: ["extra": true])
        XCTAssertThrowsError(try decode(dictPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for dictionary additional_rate_limits, got \(error)")
                return
            }
        }

        // Number
        let numberPayload = makePayload(additionalRateLimits: 42)
        XCTAssertThrowsError(try decode(numberPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for number additional_rate_limits, got \(error)")
                return
            }
        }

        // Boolean
        let boolPayload = makePayload(additionalRateLimits: true)
        XCTAssertThrowsError(try decode(boolPayload)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for boolean additional_rate_limits, got \(error)")
                return
            }
        }
    }

    func testMalformedSelectedWindowCannotBeSalvagedWithTryOrAliases() throws {
        // camelCase usedPercent
        let camelUsedJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "usedPercent": 74,
                    "limit_window_seconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(camelUsedJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for camelCase usedPercent, got \(error)")
                return
            }
        }

        // resetsAt alias
        let resetsAtAliasJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limit_window_seconds": 18000,
                    "resetsAt": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(resetsAtAliasJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for resetsAt alias, got \(error)")
                return
            }
        }

        // camelCase limitWindowSeconds
        let camelLimitJson = """
        {
            "rate_limit": {
                "primary_window": {
                    "used_percent": 74,
                    "limitWindowSeconds": 18000,
                    "reset_at": 1787762376
                },
                "secondary_window": {
                    "used_percent": 13,
                    "limit_window_seconds": 604800,
                    "reset_at": 1788271928
                }
            }
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(camelLimitJson)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for camelCase limitWindowSeconds, got \(error)")
                return
            }
        }
    }

    func testCanonicalFeatureEqualityUsesExactUTF8BytesNotUnicodeCanonicalEquivalence() throws {
        // feature_\u{00e9} (NFC: 0xC3, 0xA9) and feature_e\u{0301} (NFD: 0x65, 0xCC, 0x81)
        // In Swift String equality: ("feature_\u{00e9}" == "feature_e\u{0301}") is true.
        // In exact UTF-8 byte equality: Data("feature_\u{00e9}".utf8) != Data("feature_e\u{0301}".utf8).
        let featureNFC = "feature_\u{00e9}"
        let featureNFD = "feature_e\u{0301}"
        XCTAssertEqual(featureNFC, featureNFD, "Precondition: Swift String equality equates canonically equivalent Unicode")
        XCTAssertNotEqual(Data(featureNFC.utf8), Data(featureNFD.utf8), "Precondition: UTF-8 byte sequences are distinct")

        let bucketNFC = makeAdditionalBucket(meteredFeature: featureNFC, limitName: "NFC Feature", used: 10)
        let bucketNFD = makeAdditionalBucket(meteredFeature: featureNFD, limitName: "NFD Feature", used: 20)

        // Must accept both without rejecting as duplicates
        let reading = try decode(makePayload(additionalRateLimits: [bucketNFC, bucketNFD]))
        XCTAssertEqual(reading.pools.count, 3) // 1 subscription + 2 extra
        let poolIDs = reading.pools.map(\.pool.rawValue)
        XCTAssertEqual(Set(poolIDs).count, 3, "Both Unicode forms must produce distinct pool IDs")

        // Retains alias-duplicate rejection (base_model_inference vs base-model-inference)
        let alias1 = makeAdditionalBucket(meteredFeature: "base_model_inference", used: 5)
        let alias2 = makeAdditionalBucket(meteredFeature: "base-model-inference", used: 10)
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [alias1, alias2]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for alias duplicates, got \(error)")
                return
            }
        }

        // Exact duplicate byte key rejected
        let dupNFC = makeAdditionalBucket(meteredFeature: featureNFC, used: 15)
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [bucketNFC, dupNFC]))) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for exact duplicate, got \(error)")
                return
            }
        }
    }

    func testMultipleSiblingEntriesWithNestedIgnoredStructuresAndExactDistinctTokens() throws {
        // Entry 0: contains nested ignored objects and arrays with quota-shaped keys
        let bucketA: [String: Any] = [
            "metered_feature": "feature_alpha",
            "limit_name": "Alpha Limit",
            "ignored_nested_object": [
                "additional_rate_limits": [
                    [
                        "metered_feature": "ignored_subfeature",
                        "rate_limit": [
                            "primary_window": [
                                "limit_window_seconds": 99999,
                                "reset_at": 1999999999,
                                "used_percent": 99
                            ]
                        ]
                    ]
                ],
                "rate_limit": [
                    "primary_window": [
                        "limit_window_seconds": 88888,
                        "reset_at": 1888888888,
                        "used_percent": 88
                    ]
                ]
            ],
            "rate_limit": [
                "allowed": true,
                "limit_reached": false,
                "primary_window": [
                    "limit_window_seconds": 18000,
                    "reset_at": 1788717604,
                    "used_percent": 15
                ]
            ]
        ]

        // Entry 1: contains distinct reset tokens in both primary and secondary slots, plus ignored quota keys
        let bucketB: [String: Any] = [
            "metered_feature": "feature_beta",
            "limit_name": "Beta Limit",
            "extra_ignored": [
                "additional_rate_limits": [
                    [
                        "metered_feature": "ignored_subfeature_b",
                        "rate_limit": [
                            "secondary_window": [
                                "limit_window_seconds": 77777,
                                "reset_at": 1777777777,
                                "used_percent": 77
                            ]
                        ]
                    ]
                ]
            ],
            "rate_limit": [
                "allowed": true,
                "limit_reached": false,
                "primary_window": [
                    "limit_window_seconds": 18000,
                    "reset_at": 1788718000,
                    "used_percent": 25
                ],
                "secondary_window": [
                    "limit_window_seconds": 604800,
                    "reset_at": 1789288000,
                    "used_percent": 40
                ]
            ]
        ]

        // Entry 2: base_model_inference with distinct weekly reset token and ignored array containing quota keys
        let bucketC: [String: Any] = [
            "metered_feature": "base_model_inference",
            "limit_name": "Reserve Limit",
            "ignored_array": [
                [
                    "rate_limit": [
                        "primary_window": [
                            "limit_window_seconds": 55555,
                            "reset_at": 1555555555,
                            "used_percent": 55
                        ]
                    ]
                ]
            ],
            "rate_limit": [
                "allowed": true,
                "limit_reached": false,
                "primary_window": [
                    "limit_window_seconds": 604800,
                    "reset_at": 1789289000,
                    "used_percent": 55
                ]
            ]
        ]

        // Forward order: [A, B, C]
        let readingFwd = try decode(makePayload(additionalRateLimits: [bucketA, bucketB, bucketC]))
        XCTAssertEqual(readingFwd.pools.count, 4) // subscription + 3 extra
        XCTAssertEqual(readingFwd.windows.count, 6) // 2 subscription + 1 A + 2 B + 1 C

        let winAFwd = try XCTUnwrap(readingFwd.windows.first { $0.used.used == 15.0 })
        XCTAssertEqual(winAFwd.period, .session)
        XCTAssertEqual(winAFwd.resetsAt, Date(timeIntervalSince1970: 1788717604))

        let winBPrimaryFwd = try XCTUnwrap(readingFwd.windows.first { $0.used.used == 25.0 })
        XCTAssertEqual(winBPrimaryFwd.period, .session)
        XCTAssertEqual(winBPrimaryFwd.resetsAt, Date(timeIntervalSince1970: 1788718000))

        let winBSecondaryFwd = try XCTUnwrap(readingFwd.windows.first { $0.used.used == 40.0 })
        XCTAssertEqual(winBSecondaryFwd.period, .weekly)
        XCTAssertEqual(winBSecondaryFwd.resetsAt, Date(timeIntervalSince1970: 1789288000))

        let winCFwd = try XCTUnwrap(readingFwd.windows.first { $0.used.used == 55.0 })
        XCTAssertEqual(winCFwd.period, .weekly)
        XCTAssertEqual(winCFwd.resetsAt, Date(timeIntervalSince1970: 1789289000))

        // Reversed order: [C, B, A]
        let readingRev = try decode(makePayload(additionalRateLimits: [bucketC, bucketB, bucketA]))
        XCTAssertEqual(readingRev.pools.count, 4)
        XCTAssertEqual(readingRev.windows.count, 6)

        // Exact tuple assertions for all windows
        let winARev = try XCTUnwrap(readingRev.windows.first { $0.id == winAFwd.id })
        XCTAssertEqual(winARev.pool, winAFwd.pool)
        XCTAssertEqual(winARev.period, winAFwd.period)
        XCTAssertEqual(winARev.used.used, 15.0)
        XCTAssertEqual(winARev.resetsAt, Date(timeIntervalSince1970: 1788717604))

        let winBPrimaryRev = try XCTUnwrap(readingRev.windows.first { $0.id == winBPrimaryFwd.id })
        XCTAssertEqual(winBPrimaryRev.pool, winBPrimaryFwd.pool)
        XCTAssertEqual(winBPrimaryRev.period, winBPrimaryFwd.period)
        XCTAssertEqual(winBPrimaryRev.used.used, 25.0)
        XCTAssertEqual(winBPrimaryRev.resetsAt, Date(timeIntervalSince1970: 1788718000))

        let winBSecondaryRev = try XCTUnwrap(readingRev.windows.first { $0.id == winBSecondaryFwd.id })
        XCTAssertEqual(winBSecondaryRev.pool, winBSecondaryFwd.pool)
        XCTAssertEqual(winBSecondaryRev.period, winBSecondaryFwd.period)
        XCTAssertEqual(winBSecondaryRev.used.used, 40.0)
        XCTAssertEqual(winBSecondaryRev.resetsAt, Date(timeIntervalSince1970: 1789288000))

        let winCRev = try XCTUnwrap(readingRev.windows.first { $0.id == winCFwd.id })
        XCTAssertEqual(winCRev.pool, winCFwd.pool)
        XCTAssertEqual(winCRev.period, winCFwd.period)
        XCTAssertEqual(winCRev.used.used, 55.0)
        XCTAssertEqual(winCRev.resetsAt, Date(timeIntervalSince1970: 1789289000))
    }

    func testMalformedNonDictionaryLaterElementInAdditionalLimitsThrowsInvalidPayload() throws {
        let validBucket = makeAdditionalBucket(meteredFeature: "valid_feature", used: 10)
        let payload: [String: Any] = [
            "rate_limit": [
                "allowed": true,
                "limit_reached": false,
                "primary_window": [
                    "limit_window_seconds": 18000,
                    "reset_at": 1788717604,
                    "used_percent": 10
                ]
            ],
            "additional_rate_limits": [
                validBucket,
                "not_a_dictionary_entry"
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        XCTAssertThrowsError(try decode(data)) { error in
            guard case ReadFailure.invalidPayload(let msg) = error else {
                XCTFail("Expected invalidPayload, got \(error)")
                return
            }
            XCTAssertEqual(msg, "additional_rate_limits element is not a JSON dictionary")
        }
    }

    func testLaterFractionalResetAtThrowsInvalidPayload() throws {
        let json = """
        {
            "rate_limit": {
                "primary_window": {
                    "limit_window_seconds": 18000,
                    "reset_at": 1788717604,
                    "used_percent": 10
                }
            },
            "additional_rate_limits": [
                {
                    "metered_feature": "feature_one",
                    "rate_limit": {
                        "primary_window": {
                            "limit_window_seconds": 18000,
                            "reset_at": 1788717604,
                            "used_percent": 10
                        }
                    }
                },
                {
                    "metered_feature": "feature_two",
                    "rate_limit": {
                        "primary_window": {
                            "limit_window_seconds": 18000,
                            "reset_at": 1788717604.5,
                            "used_percent": 20
                        }
                    }
                }
            ]
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(json)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload for fractional reset_at, got \(error)")
                return
            }
        }
    }

    func testEscapedDuplicateConsumedKeyRejectsFailClosed() throws {
        // First additional entry is valid; second additional entry has escaped duplicate key in primary_window
        let json = """
        {
            "rate_limit": {
                "primary_window": {
                    "limit_window_seconds": 18000,
                    "reset_at": 1788717604,
                    "used_percent": 10
                }
            },
            "additional_rate_limits": [
                {
                    "metered_feature": "feature_one",
                    "rate_limit": {
                        "primary_window": {
                            "limit_window_seconds": 18000,
                            "reset_at": 1788717604,
                            "used_percent": 15
                        }
                    }
                },
                {
                    "metered_feature": "feature_two",
                    "rate_limit": {
                        "primary_window": {
                            "limit_window_seconds": 18000,
                            "reset_at": 1788718000,
                            "used_percent": 25,
                            "\\u0075sed_percent": 30
                        }
                    }
                }
            ]
        }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try decode(json)) { error in
            guard case ReadFailure.invalidPayload(let msg) = error else {
                XCTFail("Expected invalidPayload for duplicate key, got \(error)")
                return
            }
            XCTAssertEqual(msg, "Duplicate key in JSON object")
        }
    }

    func testDisplaySanitizerTrustBoundaryCases() throws {
        // 1. Control character removal: \u{0000}, \u{0007}, \u{001B} stripped from limit_name
        let controlBucket = makeAdditionalBucket(
            meteredFeature: "custom_feature",
            limitName: "My\u{0000}Cool\u{0007}Feature\u{001B}Name",
            used: 10
        )
        let readingControl = try decode(makePayload(additionalRateLimits: [controlBucket]))
        let poolControl = try XCTUnwrap(readingControl.pools.first { $0.displayName.contains("My") })
        XCTAssertEqual(poolControl.displayName, "MyCoolFeatureName")

        // 2. Whitespace-only limit_name falls back to feature string
        let whitespaceBucket = makeAdditionalBucket(
            meteredFeature: "my_worker_pool",
            limitName: "   \t\n  ",
            used: 10
        )
        let readingWhitespace = try decode(makePayload(additionalRateLimits: [whitespaceBucket]))
        let poolWhitespace = try XCTUnwrap(readingWhitespace.pools.first { $0.pool.rawValue.contains("codex.extra.") })
        XCTAssertEqual(poolWhitespace.displayName, "my_worker_pool")

        // 3. Whitespace-only limit_name on base_model_inference falls back to default label
        let whitespaceReserveBucket = makeAdditionalBucket(
            meteredFeature: "base_model_inference",
            limitName: "   \t\n  ",
            used: 10
        )
        let readingReserve = try decode(makePayload(additionalRateLimits: [whitespaceReserveBucket]))
        let poolReserve = try XCTUnwrap(readingReserve.pools.first { $0.pool.rawValue == "codex.base-model-inference" })
        XCTAssertEqual(poolReserve.displayName, "Codex base-model inference")

        // 4. Long grapheme cluster limit_name is bounded to exactly 80 Character grapheme clusters
        let longGraphemes = String(repeating: "🚀", count: 100) // 100 emoji grapheme clusters
        let longBucket = makeAdditionalBucket(
            meteredFeature: "emoji_pool",
            limitName: longGraphemes,
            used: 10
        )
        let readingLong = try decode(makePayload(additionalRateLimits: [longBucket]))
        let poolLong = try XCTUnwrap(readingLong.pools.first { $0.pool.rawValue.contains("codex.extra.") })
        XCTAssertEqual(poolLong.displayName.count, 80, "Display name must be bounded to exactly 80 Swift Character grapheme clusters")
        XCTAssertTrue(poolLong.displayName.hasSuffix("\u{2026}"), "Truncated display name must end with ellipsis")
        // 5. Long metered_feature fallback (when limit_name is whitespace or nil) is bounded to 80 Character grapheme clusters
        let longFeature = "feature_" + String(repeating: "x", count: 100)
        let longFeatureBucket = makeAdditionalBucket(
            meteredFeature: longFeature,
            limitName: "   ",
            used: 10
        )
        let readingLongFeature = try decode(makePayload(additionalRateLimits: [longFeatureBucket]))
        let poolLongFeature = try XCTUnwrap(readingLongFeature.pools.first { $0.pool.rawValue.contains("codex.extra.") })
        XCTAssertEqual(poolLongFeature.displayName.count, 80, "Feature fallback display name must be bounded to 80 Character grapheme clusters")
        XCTAssertTrue(poolLongFeature.displayName.hasSuffix("\u{2026}"), "Truncated fallback display name must end with ellipsis")
        XCTAssertEqual(String(poolLongFeature.displayName.prefix(79)), String(longFeature.prefix(79)))

        // 6. Fixed error text on untrusted input: raw control characters do not leak into user-facing error text
        let badFeatureBucket: [String: Any] = [
            "metered_feature": "bad\u{0000}feature",
            "rate_limit": [
                "allowed": true,
                "limit_reached": false,
                "primary_window": [
                    "limit_window_seconds": 18000,
                    "reset_at": 1788717604,
                    "used_percent": 10
                ]
            ]
        ]
        let badPayload = makePayload(additionalRateLimits: [badFeatureBucket])
        XCTAssertThrowsError(try decode(badPayload)) { error in
            guard case ReadFailure.invalidPayload(let msg) = error else {
                XCTFail("Expected invalidPayload for control character in metered_feature, got \(error)")
                return
            }
            XCTAssertEqual(msg, "metered_feature contains whitespace, newline, or control characters")
            XCTAssertFalse(msg.contains("\u{0000}"), "Error message must not interpolate untrusted raw control characters")
        }
    }

    func testDuplicateMeteredFeatureThrowsInvalidPayload() throws {
        let bucket1 = makeAdditionalBucket(meteredFeature: "custom_worker", limitName: "Worker 1", used: 10)
        let bucket2 = makeAdditionalBucket(meteredFeature: "custom_worker", limitName: "Worker 2", used: 20)
        XCTAssertThrowsError(try decode(makePayload(additionalRateLimits: [bucket1, bucket2]))) { error in
            guard case ReadFailure.invalidPayload(let msg) = error else {
                XCTFail("Expected invalidPayload for duplicate metered_feature, got \(error)")
                return
            }
            XCTAssertEqual(msg, "Duplicate metered_feature in additional_rate_limits")
        }
    }
}

// MARK: - A window nobody has used (plan 2026-12-14-pace-tick-and-codex-untouched.md, T1)

extension CodexUsageDecoderTests {
    private func primaryWindow(_ reading: ProviderReading) throws -> UsageWindow {
        try XCTUnwrap(reading.windows.first { $0.id.rawValue == "codex.primary" })
    }

    func testCapturedUnusedWindowsRollAndKeepTheirReset() throws {
        let multiple = try decode(multipleLimitsFixtureData)
        let sparkSession = try XCTUnwrap(multiple.windows.first { $0.id.rawValue.hasSuffix(".session") && $0.pool.rawValue.hasPrefix("codex.extra.") })
        XCTAssertEqual(sparkSession.semantics, .idleRolling)
        XCTAssertEqual(sparkSession.resetsAt, Date(timeIntervalSince1970: 1788717604), "the reset the source sent is kept")
        // Started, still at 0% (Codex sends whole percentages), counting down: reset_after_seconds 588786.
        let sparkWeekly = try XCTUnwrap(multiple.windows.first { $0.id.rawValue.hasSuffix(".weekly") && $0.pool.rawValue.hasPrefix("codex.extra.") })
        XCTAssertEqual(sparkWeekly.used, .zero)
        XCTAssertEqual(sparkWeekly.semantics, .fixedBoundary)

        let additional = try decode(additionalFixtureData,
                                    expectedAccountScope: CredentialFingerprint(of: SecretString("acc_synthetic_test_account_0001")))
        let reserveWeekly = try XCTUnwrap(additional.windows.first { $0.id.rawValue == "codex.base-model-inference.weekly" })
        XCTAssertEqual(reserveWeekly.semantics, .idleRolling)
    }

    func testAnUnusedWindowNeedsZeroUsedAndTheFullLengthLeft() throws {
        let unused = try primaryWindow(decode(makePayload(primaryUsed: 0, primaryResetAfterSeconds: 18000)))
        XCTAssertEqual(unused.semantics, .idleRolling)

        let oneUsed = try primaryWindow(decode(makePayload(primaryUsed: 1, primaryResetAfterSeconds: 18000)))
        XCTAssertEqual(oneUsed.semantics, .fixedBoundary, "used, so started")

        // Pins an assumption: an unused window reports the two values exactly equal. The live measure checks it.
        let oneSecondIn = try primaryWindow(decode(makePayload(primaryUsed: 0, primaryResetAfterSeconds: 17999)))
        XCTAssertEqual(oneSecondIn.semantics, .fixedBoundary)

        let noKey = try primaryWindow(decode(makePayload(primaryUsed: 0, primaryResetAfterSeconds: nil)))
        XCTAssertEqual(noKey.semantics, .fixedBoundary, "a missing key is not evidence")

        let weekly = try XCTUnwrap(decode(makePayload(secondaryUsed: 0, secondaryResetAfterSeconds: 604800))
            .windows.first { $0.id.rawValue == "codex.secondary" })
        XCTAssertEqual(weekly.semantics, .idleRolling)
    }

    func testMalformedResetAfterSecondsRejectsTheSnapshot() {
        let forms: [(Any, String)] = [(NSNull(), "null"), (-1, "-1"), (14907.5, "14907.5"), (true, "true"), ("18000", "\"18000\"")]
        for (value, name) in forms {
            XCTAssertThrowsError(try decode(makePayload(primaryResetAfterSeconds: value)), "reset_after_seconds \(name)") { error in
                guard case ReadFailure.invalidPayload = error else {
                    XCTFail("reset_after_seconds \(name): expected invalidPayload, got \(error)")
                    return
                }
            }
        }
    }

    func testEveryCodexWindowCarriesTheLengthTheSourceSent() throws {
        let reading = try decode(multipleLimitsFixtureData)
        XCTAssertEqual(reading.windows.count, 4)
        for window in reading.windows {
            XCTAssertEqual(window.length, window.period == .session ? 18_000 : 604_800, window.id.rawValue)
        }
        let base = try decode(makePayload())
        XCTAssertEqual(try primaryWindow(base).length, 18_000)
        XCTAssertEqual(base.windows.first { $0.id.rawValue == "codex.secondary" }?.length, 604_800)
    }

    /// No capture has an unused window in an additional entry's weekly slot (`additionalSecondaryWindow`), so this sets
    /// the captured Spark weekly's `reset_after_seconds` to its length. Without it, that slot's arm could be deleted
    /// with every test green (Neon, stage review S6).
    func testAnUnusedAdditionalWeeklyWindowRolls() throws {
        let captured = String(decoding: multipleLimitsFixtureData, as: UTF8.self)
        let started = "\"secondary_window\" : {\n          \"limit_window_seconds\" : 604800,\n          \"reset_after_seconds\" : 588786"
        XCTAssertEqual(captured.components(separatedBy: started).count, 2, "the Spark weekly window, once")
        let unused = captured.replacingOccurrences(of: started, with: started.replacingOccurrences(of: "588786", with: "604800"))
        let sparkWeekly = try XCTUnwrap(decode(Data(unused.utf8)).windows.first {
            $0.id.rawValue.hasSuffix(".weekly") && $0.pool.rawValue.hasPrefix("codex.extra.")
        })
        XCTAssertEqual(sparkWeekly.semantics, .idleRolling)
        XCTAssertEqual(sparkWeekly.resetsAt, Date(timeIntervalSince1970: 1789288390), "the reset the source sent is kept")
    }
}

