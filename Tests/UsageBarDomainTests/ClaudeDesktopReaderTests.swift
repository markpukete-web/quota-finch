import Foundation
import XCTest
import UsageBarDomain
import UsageBarProviders
@testable import UsageBarRuntime

private final class FakeDesktopCollector: ClaudeDesktopCollecting, @unchecked Sendable {
    var outcome: ClaudeDesktopHelperOutcome
    var delayNanoseconds: UInt64?

    init(outcome: ClaudeDesktopHelperOutcome, delayNanoseconds: UInt64? = nil) {
        self.outcome = outcome
        self.delayNanoseconds = delayNanoseconds
    }

    func collect() async throws -> ClaudeDesktopHelperOutcome {
        if let delay = delayNanoseconds {
            try? await Task.sleep(nanoseconds: delay)
        }
        return outcome
    }
}

final class ClaudeDesktopReaderTests: XCTestCase {
    func testReaderDescriptor() {
        let fakeCollector = FakeDesktopCollector(outcome: .failure(reason: "missing", retryAfterUnixSeconds: nil))
        let reader = ClaudeDesktopUsageReader(collector: fakeCollector)
        XCTAssertEqual(reader.descriptor.source.rawValue, "claude.desktop.usage")
        XCTAssertEqual(reader.descriptor.sourceDisplayName, "Claude Desktop")
        XCTAssertEqual(reader.descriptor.provider, .claude)
        XCTAssertEqual(reader.descriptor.cost, .free)
        XCTAssertEqual(reader.descriptor.pollInterval, 300)
        XCTAssertEqual(reader.descriptor.minimumInterval, 30)
    }

    func testReadSuccessReconstructsWindowsAndPool() async throws {
        let fakeOutcome: ClaudeDesktopHelperOutcome = .success(windows: [
            ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 42.0, resetUnixSeconds: 1770000000),
            ClaudeDesktopHelperWindowPayload(id: "claude.seven-day", used: 15.0, resetUnixSeconds: 1770500000)
        ], cloudCredit: .notGranted, freeResets: nil, monthlySpend: nil, purchasedCredit: nil)
        let collector = FakeDesktopCollector(outcome: fakeOutcome)
        let reader = ClaudeDesktopUsageReader(collector: collector)

        let reading = try await reader.read()
        XCTAssertEqual(reading.windows.count, 2)

        let fiveHour = reading.windows.first { $0.id.rawValue == "claude.five-hour" }
        XCTAssertNotNil(fiveHour)
        XCTAssertEqual(fiveHour?.used.used, 42.0)
        XCTAssertEqual(fiveHour?.displayLabel, "5h")
        XCTAssertEqual(fiveHour?.period, .session)
        XCTAssertEqual(fiveHour?.pool.rawValue, "claude.subscription")

        let sevenDay = reading.windows.first { $0.id.rawValue == "claude.seven-day" }
        XCTAssertNotNil(sevenDay)
        XCTAssertEqual(sevenDay?.used.used, 15.0)
        XCTAssertEqual(sevenDay?.displayLabel, "7d")
        XCTAssertEqual(sevenDay?.period, .weekly)
        XCTAssertEqual(sevenDay?.pool.rawValue, "claude.subscription")

        XCTAssertEqual(reading.pools.count, 1)
        XCTAssertEqual(reading.pools[0].pool.rawValue, "claude.subscription")
        XCTAssertEqual(reading.pools[0].displayName, "Claude subscription")
    }

    func testReadUnknownWindowIDThrowsInvalidPayload() async {
        let fakeOutcome: ClaudeDesktopHelperOutcome = .success(windows: [
            ClaudeDesktopHelperWindowPayload(id: "claude.twenty-four-hour", used: 10.0, resetUnixSeconds: 1770000000)
        ], cloudCredit: .notGranted, freeResets: nil, monthlySpend: nil, purchasedCredit: nil)
        let collector = FakeDesktopCollector(outcome: fakeOutcome)
        let reader = ClaudeDesktopUsageReader(collector: collector)

        do {
            _ = try await reader.read()
            XCTFail("Unknown window ID must throw invalidPayload")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .invalidPayload("claude_desktop_helper_protocol_unknown_window_id"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSQLiteCodeKeptInLocalFailure() {
        XCTAssertEqual(ClaudeDesktopUsageReader.mapFailureReason("sqlite_open_failed", retryAfterUnixSeconds: nil, detail: "SQLite 14"),
                       .transport("claude_desktop_local_sqlite_open_failed: SQLite 14"))
        XCTAssertEqual(ClaudeDesktopUsageReader.mapFailureReason("schema_projection_unavailable", retryAfterUnixSeconds: nil, detail: "SQLite 1"),
                       .unsupportedPayload("claude_desktop_local_schema_projection_unavailable: SQLite 1"))
        XCTAssertEqual(ClaudeDesktopUsageReader.mapFailureReason("sqlite_open_failed", retryAfterUnixSeconds: nil, detail: nil),
                       .transport("claude_desktop_local_sqlite_open_failed"))
    }

    func testReadFailureMappings() async {
        let cases: [(String, Double?, ReadFailure)] = [
            ("missing", nil, .unavailable(.credentialMissing)),
            ("permission-required", nil, .unavailable(.authorizationNeededNotAsked)),
            ("declined", nil, .unavailable(.authorizationDeclined)),
            ("invalid-data", nil, .unavailable(.credentialUnreadable)),
            ("expired", nil, .authenticationRequired(remedy: "Open Claude Desktop and sign in again")),
            ("organizations_http_401", nil, .authenticationRequired(remedy: "Open Claude Desktop and sign in again")),
            ("organizations_http_403", nil, .authenticationRequired(remedy: "Open Claude Desktop and sign in again")),
            ("usage_http_401", nil, .authenticationRequired(remedy: "Open Claude Desktop and sign in again")),
            ("usage_http_403", nil, .authenticationRequired(remedy: "Open Claude Desktop and sign in again")),
            // A Cloudflare challenge is a network condition and an oversized body is a payload fault; neither is a
            // sign-out, so neither may tell the user to sign in again.
            ("organizations_cloudflare_challenge", nil, .transport("claude_desktop_organizations_cloudflare_challenge")),
            ("usage_cloudflare_challenge", nil, .transport("claude_desktop_usage_cloudflare_challenge")),
            ("organizations_body_too_large", nil, .invalidPayload("claude_desktop_organizations_body_too_large")),
            ("usage_body_too_large", nil, .invalidPayload("claude_desktop_usage_body_too_large")),
            ("organizations_http_503", nil, .transport("claude_desktop_organizations_http_503")),
            ("usage_http_500", nil, .transport("claude_desktop_usage_http_500")),
            ("usage_http_100", nil, .transport("claude_desktop_usage_http_100")),
            ("usage_http_599", nil, .transport("claude_desktop_usage_http_599")),
            ("usage_http_000", nil, .transport("claude_desktop_usage_http_000")),
            ("organizations_route", nil, .transport("claude_desktop_organizations_route")),
            ("organizations_response", nil, .transport("claude_desktop_organizations_response")),
            ("organizations_transport", nil, .transport("claude_desktop_organizations_transport")),
            ("usage_route", nil, .transport("claude_desktop_usage_route")),
            ("usage_response", nil, .transport("claude_desktop_usage_response")),
            ("usage_transport", nil, .transport("claude_desktop_usage_transport")),
            ("organizations_shape", nil, .unsupportedPayload("claude_desktop_organizations_shape")),
            ("selected_org_not_member", nil, .unsupportedPayload("claude_desktop_selected_org_not_member")),
            ("usage_payload_invalid", nil, .invalidPayload("claude_desktop_usage_payload_invalid")),
            ("collect_deadline", nil, .transport("claude_desktop_helper_collect_deadline")),
            ("unknown_custom_token", nil, .unsupportedPayload("claude_desktop_helper_protocol_unknown_reason")),
            // The status reasons accept exactly three ASCII digits and never the four statuses that have their own
            // reason; "5\u{0301}" is one Character inside "0"..."9" (Fable, plan confirmation N1).
            ("usage_http_status", nil, .unsupportedPayload("claude_desktop_helper_protocol_unknown_reason")),
            ("usage_http_200", nil, .unsupportedPayload("claude_desktop_helper_protocol_unknown_reason")),
            ("usage_http_429", nil, .unsupportedPayload("claude_desktop_helper_protocol_unknown_reason")),
            ("usage_http_1000", nil, .unsupportedPayload("claude_desktop_helper_protocol_unknown_reason")),
            ("usage_http_50", nil, .unsupportedPayload("claude_desktop_helper_protocol_unknown_reason")),
            ("usage_http_5x0", nil, .unsupportedPayload("claude_desktop_helper_protocol_unknown_reason")),
            ("usage_http_5\u{0660}0", nil, .unsupportedPayload("claude_desktop_helper_protocol_unknown_reason")),
            ("usage_http_5\u{0301}00", nil, .unsupportedPayload("claude_desktop_helper_protocol_unknown_reason"))
        ]

        for (reason, retry, expectedFailure) in cases {
            let collector = FakeDesktopCollector(outcome: .failure(reason: reason, retryAfterUnixSeconds: retry))
            let reader = ClaudeDesktopUsageReader(collector: collector)

            do {
                _ = try await reader.read()
                XCTFail("Must throw for reason: \(reason)")
            } catch let failure as ReadFailure {
                XCTAssertEqual(failure, expectedFailure, "Mismatch for reason: \(reason)")
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testTransportFailureDetailIsAppended() async {
        let detail = "Network request failed: offline (-1009)"
        let collector = FakeDesktopCollector(outcome: .failure(reason: "usage_transport", retryAfterUnixSeconds: nil, detail: detail))
        let reader = ClaudeDesktopUsageReader(collector: collector)

        do {
            _ = try await reader.read()
            XCTFail("Must throw")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .transport("claude_desktop_usage_transport: Network request failed: offline (-1009)"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRateLimitedFailureMapping() async {
        let targetDate = Date(timeIntervalSince1970: 1770000500)
        let collector = FakeDesktopCollector(outcome: .failure(reason: "rate_limited", retryAfterUnixSeconds: 1770000500))
        let reader = ClaudeDesktopUsageReader(collector: collector)

        do {
            _ = try await reader.read()
            XCTFail("Must throw rateLimited")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .rateLimited(until: targetDate))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testPreCancellationWithdrawsResult() async {
        let collector = FakeDesktopCollector(outcome: .success(windows: [
            ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 10.0, resetUnixSeconds: 1770000000)
        ], cloudCredit: .notGranted, freeResets: nil, monthlySpend: nil, purchasedCredit: nil))
        let reader = ClaudeDesktopUsageReader(collector: collector)

        let task = Task {
            // Cancel before checking cancellation in reader
            withUnsafeCurrentTask { $0?.cancel() }
            return try await reader.read()
        }

        do {
            _ = try await task.value
            XCTFail("Cancelled task must throw CancellationError")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testTaskCancelledDuringAwaitedDetachedWorkWithdrawsResult() async {
        // Collector takes 100ms
        let collector = FakeDesktopCollector(
            outcome: .success(windows: [
                ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 10.0, resetUnixSeconds: 1770000000)
            ], cloudCredit: .notGranted, freeResets: nil, monthlySpend: nil, purchasedCredit: nil),
            delayNanoseconds: 100_000_000
        )
        let reader = ClaudeDesktopUsageReader(collector: collector)

        let task = Task {
            try await reader.read()
        }
        // Cancel task while collect is in-flight
        try? await Task.sleep(nanoseconds: 10_000_000)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Awaiting task cancelled during collect must withdraw valid result and throw CancellationError")
        } catch is CancellationError {
            // Success: valid runner result was withdrawn and CancellationError was published!
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    // MARK: - Test 16: Red first. Scoped window and new helper failure reason mappings
    func testReadScopedWindowAndNewFailureMappings() async throws {
        let validScopedID = "claude.scoped.0123456789abcdef0123456789abcdef01234567.weekly"

        // 1. Scoped window with name -> reading with Fable pool
        let successOutcome: ClaudeDesktopHelperOutcome = .success(windows: [
            ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 38.0, resetUnixSeconds: 1770000000),
            ClaudeDesktopHelperWindowPayload(id: validScopedID, used: 31.0, resetUnixSeconds: 1770500000, poolDisplayName: "Fable")
        ], cloudCredit: .notGranted, freeResets: nil, monthlySpend: nil, purchasedCredit: nil)
        let reader = ClaudeDesktopUsageReader(collector: FakeDesktopCollector(outcome: successOutcome))
        let reading = try await reader.read()
        XCTAssertEqual(reading.windows.count, 2)
        XCTAssertEqual(reading.pools.count, 2)
        XCTAssertEqual(reading.pools[1].displayName, "Fable")
        XCTAssertEqual(reading.pools[1].pool.rawValue, "claude.scoped.0123456789abcdef0123456789abcdef01234567")

        // 2. Malformed scoped id with no name -> unknown_window_id
        let badIdOutcome: ClaudeDesktopHelperOutcome = .success(windows: [
            ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 38.0, resetUnixSeconds: 1770000000),
            ClaudeDesktopHelperWindowPayload(id: "claude.scoped.bad.weekly", used: 31.0, resetUnixSeconds: 1770500000)
        ], cloudCredit: .notGranted, freeResets: nil, monthlySpend: nil, purchasedCredit: nil)
        let readerBadId = ClaudeDesktopUsageReader(collector: FakeDesktopCollector(outcome: badIdOutcome))
        do {
            _ = try await readerBadId.read()
            XCTFail("Must throw unknown_window_id")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .invalidPayload("claude_desktop_helper_protocol_unknown_window_id"))
        }

        // 3. Valid scoped id with no name -> window_keys_invalid
        let missingNameOutcome: ClaudeDesktopHelperOutcome = .success(windows: [
            ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 38.0, resetUnixSeconds: 1770000000),
            ClaudeDesktopHelperWindowPayload(id: validScopedID, used: 31.0, resetUnixSeconds: 1770500000, poolDisplayName: nil)
        ], cloudCredit: .notGranted, freeResets: nil, monthlySpend: nil, purchasedCredit: nil)
        let readerMissingName = ClaudeDesktopUsageReader(collector: FakeDesktopCollector(outcome: missingNameOutcome))
        do {
            _ = try await readerMissingName.read()
            XCTFail("Must throw window_keys_invalid")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .invalidPayload("claude_desktop_helper_protocol_window_keys_invalid"))
        }

        // 4. Core window with poolDisplayName -> window_keys_invalid
        let coreWithNameOutcome: ClaudeDesktopHelperOutcome = .success(windows: [
            ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 38.0, resetUnixSeconds: 1770000000, poolDisplayName: "Claude")
        ], cloudCredit: .notGranted, freeResets: nil, monthlySpend: nil, purchasedCredit: nil)
        let readerCoreWithName = ClaudeDesktopUsageReader(collector: FakeDesktopCollector(outcome: coreWithNameOutcome))
        do {
            _ = try await readerCoreWithName.read()
            XCTFail("Must throw window_keys_invalid")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .invalidPayload("claude_desktop_helper_protocol_window_keys_invalid"))
        }

        // 5. Scoped window alone -> core_window_missing
        let scopedAloneOutcome: ClaudeDesktopHelperOutcome = .success(windows: [
            ClaudeDesktopHelperWindowPayload(id: validScopedID, used: 31.0, resetUnixSeconds: 1770500000, poolDisplayName: "Fable")
        ], cloudCredit: .notGranted, freeResets: nil, monthlySpend: nil, purchasedCredit: nil)
        let readerScopedAlone = ClaudeDesktopUsageReader(collector: FakeDesktopCollector(outcome: scopedAloneOutcome))
        do {
            _ = try await readerScopedAlone.read()
            XCTFail("Must throw core_window_missing")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .invalidPayload("claude_desktop_helper_protocol_core_window_missing"))
        }

        // 6. The four new helper reasons map as in the table
        let newFailures: [(String, ReadFailure)] = [
            ("usage_payload_too_deep", .invalidPayload("claude_desktop_usage_payload_too_deep")),
            ("usage_limits_invalid", .invalidPayload("claude_desktop_usage_limits_invalid")),
            ("usage_scoped_limit_invalid", .invalidPayload("claude_desktop_usage_scoped_limit_invalid")),
            ("usage_scoped_limit_count", .unsupportedPayload("claude_desktop_usage_scoped_limit_count"))
        ]
        for (reason, expectedFailure) in newFailures {
            let mapped = ClaudeDesktopUsageReader.mapFailureReason(reason, retryAfterUnixSeconds: nil, detail: nil)
            XCTAssertEqual(mapped, expectedFailure)
        }
    }

    func testMapFailureReasonCloudCreditInvalid() {
        let mapped = ClaudeDesktopUsageReader.mapFailureReason("usage_cloud_credit_invalid", retryAfterUnixSeconds: nil, detail: nil)
        XCTAssertEqual(mapped, .invalidPayload("claude_desktop_usage_cloud_credit_invalid"))
    }

    func testSuccessOutcomeCreditReachesProviderReading() async throws {
        let expiry = Date(timeIntervalSince1970: 1793865540)
        let credit = CloudCredit.granted(
            limitDollars: 300,
            remainingDollars: 233.33147400000001,
            expiresAt: expiry,
            locked: false
        )
        let outcome: ClaudeDesktopHelperOutcome = .success(windows: [
            ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 38.0, resetUnixSeconds: 1770000000)
        ], cloudCredit: credit, freeResets: nil, monthlySpend: nil, purchasedCredit: nil)
        let reader = ClaudeDesktopUsageReader(collector: FakeDesktopCollector(outcome: outcome))
        let reading = try await reader.read()
        XCTAssertEqual(reading.cloudCredit, credit)

        let notGrantedOutcome: ClaudeDesktopHelperOutcome = .success(windows: [
            ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 38.0, resetUnixSeconds: 1770000000)
        ], cloudCredit: .notGranted, freeResets: nil, monthlySpend: nil, purchasedCredit: nil)
        let readerNotGranted = ClaudeDesktopUsageReader(collector: FakeDesktopCollector(outcome: notGrantedOutcome))
        let readingNotGranted = try await readerNotGranted.read()
        XCTAssertEqual(readingNotGranted.cloudCredit, CloudCredit.notGranted)
    }

    func testSuccessOutcomeFreeResetsReachesProviderReading() async throws {
        let date = Date(timeIntervalSince1970: 1792684800)
        let outcomeWithResets: ClaudeDesktopHelperOutcome = .success(
            windows: [
                ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 38.0, resetUnixSeconds: 1770000000)
            ],
            cloudCredit: .notGranted,
            freeResets: .available(expiries: [date]),
            monthlySpend: nil,
            purchasedCredit: nil
        )
        let readerWithResets = ClaudeDesktopUsageReader(collector: FakeDesktopCollector(outcome: outcomeWithResets))
        let readingWithResets = try await readerWithResets.read()
        XCTAssertEqual(readingWithResets.freeResets, .available(expiries: [date]))

        let outcomeNil: ClaudeDesktopHelperOutcome = .success(
            windows: [
                ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 38.0, resetUnixSeconds: 1770000000)
            ],
            cloudCredit: .notGranted,
            freeResets: nil,
            monthlySpend: nil,
            purchasedCredit: nil
        )
        let readerNil = ClaudeDesktopUsageReader(collector: FakeDesktopCollector(outcome: outcomeNil))
        let readingNil = try await readerNil.read()
        XCTAssertNil(readingNil.freeResets)
    }

    func testSuccessOutcomeMonthlySpendAndPurchasedCreditReachProviderReading() async throws {
        let spend = MonthlySpend.on(usedMinorUnits: 847, limitMinorUnits: 3500, decimalPlaces: 2, currency: "AUD")
        let balance = PurchasedCredit.balance(minorUnits: 5492, exponent: 2, currency: "AUD")
        let outcome: ClaudeDesktopHelperOutcome = .success(
            windows: [
                ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 38.0, resetUnixSeconds: 1770000000)
            ],
            cloudCredit: .notGranted,
            freeResets: nil,
            monthlySpend: spend,
            purchasedCredit: balance
        )
        let reader = ClaudeDesktopUsageReader(collector: FakeDesktopCollector(outcome: outcome))
        let reading = try await reader.read()
        XCTAssertEqual(reading.monthlySpend, spend)
        XCTAssertEqual(reading.purchasedCredit, balance)

        let outcomeNil: ClaudeDesktopHelperOutcome = .success(
            windows: [
                ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 38.0, resetUnixSeconds: 1770000000)
            ],
            cloudCredit: .notGranted,
            freeResets: nil,
            monthlySpend: nil,
            purchasedCredit: nil
        )
        let readerNil = ClaudeDesktopUsageReader(collector: FakeDesktopCollector(outcome: outcomeNil))
        let readingNil = try await readerNil.read()
        XCTAssertNil(readingNil.monthlySpend)
        XCTAssertNil(readingNil.purchasedCredit)
    }

    func testMapFailureReasonDesign8Failures() {
        let failures: [(String, ReadFailure)] = [
            ("usage_duplicate_key", .invalidPayload("claude_desktop_usage_duplicate_key")),
            ("usage_number_too_long", .invalidPayload("claude_desktop_usage_number_too_long")),
            ("usage_extra_usage_invalid_object", .invalidPayload("claude_desktop_usage_extra_usage_invalid_object")),
            ("usage_extra_usage_invalid_enabled", .invalidPayload("claude_desktop_usage_extra_usage_invalid_enabled")),
            ("usage_extra_usage_invalid_currency", .invalidPayload("claude_desktop_usage_extra_usage_invalid_currency")),
            ("usage_extra_usage_invalid_scale", .invalidPayload("claude_desktop_usage_extra_usage_invalid_scale")),
            ("usage_extra_usage_invalid_limit", .invalidPayload("claude_desktop_usage_extra_usage_invalid_limit")),
            ("usage_extra_usage_invalid_used", .invalidPayload("claude_desktop_usage_extra_usage_invalid_used"))
        ]
        for (reason, expectedFailure) in failures {
            let mapped = ClaudeDesktopUsageReader.mapFailureReason(reason, retryAfterUnixSeconds: nil, detail: nil)
            XCTAssertEqual(mapped, expectedFailure)
        }
    }
}
