import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders

final class CodexResetCreditsDecoderTests: XCTestCase {
    private var fixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/codex-rate-limit-reset-credits.json")
        return try! Data(contentsOf: url)
    }

    // MARK: - Fixture

    func testFixtureYieldsMillisecondPrecisionDate() throws {
        let resets = try CodexResetCreditsDecoder.decode(fixtureData)
        XCTAssertEqual(resets, .available(expiries: [Date(timeIntervalSince1970: 1794004382.770)]))
    }

    // MARK: - Accepted

    func testAcceptedEmptyCreditsWithCountZero() throws {
        let json = #"{"credits":[],"available_count":0}"#
        let resets = try CodexResetCreditsDecoder.decode(Data(json.utf8))
        XCTAssertEqual(resets, .available(expiries: []))
    }

    func testAcceptedOneRedeemedCreditWithCountZero() throws {
        let json = #"{"credits":[{"status":"redeemed"}],"available_count":0}"#
        let resets = try CodexResetCreditsDecoder.decode(Data(json.utf8))
        XCTAssertEqual(resets, .available(expiries: []))
    }

    func testAcceptedTwoAvailableCreditsLatestFirstPreservesOrder() throws {
        let json = """
        {
          "credits": [
            {
              "status": "available",
              "reset_type": "codex_rate_limits",
              "is_supported_by_plan": true,
              "expires_at": "2026-11-20T09:00:00Z"
            },
            {
              "status": "available",
              "reset_type": "codex_rate_limits",
              "is_supported_by_plan": true,
              "expires_at": "2026-11-06T22:33:02.770779Z"
            }
          ],
          "available_count": 2
        }
        """
        let resets = try CodexResetCreditsDecoder.decode(Data(json.utf8))
        let expectedDates = [
            Date(timeIntervalSince1970: 1795165200.0),
            Date(timeIntervalSince1970: 1794004382.770)
        ]
        XCTAssertEqual(resets, .available(expiries: expectedDates))
    }

    func testAcceptedExpiresAtWithoutFractionalSeconds() throws {
        let json = """
        {
          "credits": [
            {
              "status": "available",
              "reset_type": "codex_rate_limits",
              "is_supported_by_plan": true,
              "expires_at": "2026-11-06T22:33:02Z"
            }
          ],
          "available_count": 1
        }
        """
        let resets = try CodexResetCreditsDecoder.decode(Data(json.utf8))
        XCTAssertEqual(resets, .available(expiries: [Date(timeIntervalSince1970: 1794004382.0)]))
    }

    func testAcceptedTwoAvailableCreditsWithSameExpiryAndCountTwo() throws {
        let json = """
        {
          "credits": [
            {
              "status": "available",
              "reset_type": "codex_rate_limits",
              "is_supported_by_plan": true,
              "expires_at": "2026-11-06T22:33:02Z"
            },
            {
              "status": "available",
              "reset_type": "codex_rate_limits",
              "is_supported_by_plan": true,
              "expires_at": "2026-11-06T22:33:02Z"
            }
          ],
          "available_count": 2
        }
        """
        let resets = try CodexResetCreditsDecoder.decode(Data(json.utf8))
        let d = Date(timeIntervalSince1970: 1794004382.0)
        XCTAssertEqual(resets, .available(expiries: [d, d]))
    }

    func testAcceptedTwoAvailableCreditsBothInPastWithCountTwo() throws {
        let json = """
        {
          "credits": [
            {
              "status": "available",
              "reset_type": "codex_rate_limits",
              "is_supported_by_plan": true,
              "expires_at": "2020-01-01T00:00:00Z"
            },
            {
              "status": "available",
              "reset_type": "codex_rate_limits",
              "is_supported_by_plan": true,
              "expires_at": "2020-02-01T00:00:00Z"
            }
          ],
          "available_count": 2
        }
        """
        let resets = try CodexResetCreditsDecoder.decode(Data(json.utf8))
        let d1 = Date(timeIntervalSince1970: 1577836800.0)
        let d2 = Date(timeIntervalSince1970: 1580515200.0)
        XCTAssertEqual(resets, .available(expiries: [d1, d2]))
    }

    // MARK: - Positive controls for duplicate scan

    func testPositiveControlSameKeysInTwoDifferentCreditObjects() throws {
        let json = """
        {
          "credits": [
            {
              "status": "available",
              "reset_type": "codex_rate_limits",
              "is_supported_by_plan": true,
              "expires_at": "2026-11-06T22:33:02Z"
            },
            {
              "status": "available",
              "reset_type": "codex_rate_limits",
              "is_supported_by_plan": true,
              "expires_at": "2026-11-06T22:33:02Z"
            }
          ],
          "available_count": 2
        }
        """
        let resets = try CodexResetCreditsDecoder.decode(Data(json.utf8))
        let d = Date(timeIntervalSince1970: 1794004382.0)
        XCTAssertEqual(resets, .available(expiries: [d, d]))
    }

    func testPositiveControlConsumedKeySpelledWithUnicodeEscape() throws {
        let json = #"{"credits":[{"\u0073tatus":"available","reset_type":"codex_rate_limits","is_supported_by_plan":true,"expires_at":"2026-11-06T22:33:02Z"}],"available_count":1}"#
        let resets = try CodexResetCreditsDecoder.decode(Data(json.utf8))
        XCTAssertEqual(resets, .available(expiries: [Date(timeIntervalSince1970: 1794004382.0)]))
    }

    func testPositiveControlStringValueHoldingEscapedPunctuation() throws {
        let json = #"{"credits":[{"status":"available","reset_type":"codex_rate_limits","is_supported_by_plan":true,"expires_at":"2026-11-06T22:33:02Z","title":"a\":{}[]b"}],"available_count":1}"#
        let resets = try CodexResetCreditsDecoder.decode(Data(json.utf8))
        XCTAssertEqual(resets, .available(expiries: [Date(timeIntervalSince1970: 1794004382.0)]))
    }

    // MARK: - Rejected structure

    func testRejectedRootAnArray() {
        let json = #"[{"credits":[],"available_count":0}]"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
        }
    }

    func testRejectedNotJSON() {
        let data = Data("not json".utf8)
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(data)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(detail, "Invalid JSON")
        }
    }

    func testRejectedUnterminatedString() {
        let data = Data(#"{"credits": ["unterminated"# .utf8)
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(data)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(detail, "Invalid JSON")
        }
    }

    func testRejectedCreditsMissing() {
        let json = #"{"available_count":0}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
        }
    }

    func testRejectedCreditsAnObject() {
        let json = #"{"credits":{},"available_count":0}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
        }
    }

    func testRejectedAvailableCountMissing() {
        let json = #"{"credits":[]}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
        }
    }

    func testRejectedAvailableCountNegative() {
        let json = #"{"credits":[],"available_count":-1}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
        }
    }

    func testRejectedAvailableCountNonInteger() {
        let json = #"{"credits":[],"available_count":1.5}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
        }
    }

    func testRejectedAvailableCountBoolean() {
        let json = #"{"credits":[],"available_count":true}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
        }
    }

    func testRejectedAvailableCountString() {
        let json = #"{"credits":[],"available_count":"1"}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
        }
    }

    func testRejectedCreditIsAString() {
        let json = #"{"credits":["not an object"],"available_count":0}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
        }
    }

    func testRejectedStatusMissing() {
        let json = #"{"credits":[{}],"available_count":0}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
        }
    }

    func testRejectedStatusNotAString() {
        let json = #"{"credits":[{"status":1}],"available_count":0}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
        }
    }

    func testRejectedStatusPendingWithCountZero() {
        let json = #"{"credits":[{"status":"pending"}],"available_count":0}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.unsupportedPayload(let detail) = error else {
                return XCTFail("Expected unsupportedPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Unsupported "), "Expected 'Unsupported ' prefix, got: \(detail)")
            XCTAssertFalse(detail.contains("pending"), "Message must not quote pending, got: \(detail)")
        }
    }

    func testRejectedAvailableCreditExpiresAtMissing() {
        let json = #"{"credits":[{"status":"available","reset_type":"codex_rate_limits","is_supported_by_plan":true}],"available_count":1}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
        }
    }

    func testRejectedAvailableCreditExpiresAtNull() {
        let json = #"{"credits":[{"status":"available","reset_type":"codex_rate_limits","is_supported_by_plan":true,"expires_at":null}],"available_count":1}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
        }
    }

    func testRejectedAvailableCreditExpiresAtUnparseableTomorrow() {
        let json = #"{"credits":[{"status":"available","reset_type":"codex_rate_limits","is_supported_by_plan":true,"expires_at":"tomorrow"}],"available_count":1}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
            XCTAssertTrue(detail.contains("expires_at"), "Expected detail naming expires_at, got: \(detail)")
        }
    }

    func testRejectedAvailableCreditIsSupportedByPlanMissing() {
        let json = #"{"credits":[{"status":"available","reset_type":"codex_rate_limits","expires_at":"2026-11-06T22:33:02Z"}],"available_count":1}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
        }
    }

    func testRejectedAvailableCreditIsSupportedByPlanNumber() {
        let json = #"{"credits":[{"status":"available","reset_type":"codex_rate_limits","is_supported_by_plan":1,"expires_at":"2026-11-06T22:33:02Z"}],"available_count":1}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Invalid "), "Expected 'Invalid ' prefix, got: \(detail)")
        }
    }

    func testRejectedAvailableCreditIsSupportedByPlanFalse() {
        let json = #"{"credits":[{"status":"available","reset_type":"codex_rate_limits","is_supported_by_plan":false,"expires_at":"2026-11-06T22:33:02Z"}],"available_count":1}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.unsupportedPayload(let detail) = error else {
                return XCTFail("Expected unsupportedPayload, got \(error)")
            }
            XCTAssertTrue(detail.hasPrefix("Unsupported "), "Expected 'Unsupported ' prefix, got: \(detail)")
        }
    }

    // Codex, PR #8: a reset category the 8 Oct capture did not show is rejected, not counted as a Codex free reset.
    func testRejectedAvailableCreditResetTypeOther() {
        let json = #"{"credits":[{"status":"available","reset_type":"codex_other","is_supported_by_plan":true,"expires_at":"2026-11-06T22:33:02Z"}],"available_count":1}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            XCTAssertEqual(error as? ReadFailure, .unsupportedPayload("Unsupported credit reset_type"))
        }
    }

    func testRejectedAvailableCreditResetTypeMissing() {
        let json = #"{"credits":[{"status":"available","is_supported_by_plan":true,"expires_at":"2026-11-06T22:33:02Z"}],"available_count":1}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            XCTAssertEqual(error as? ReadFailure, .invalidPayload("Invalid credit reset_type: missing"))
        }
    }

    func testRejectedAvailableCreditResetTypeNumber() {
        let json = #"{"credits":[{"status":"available","reset_type":1,"is_supported_by_plan":true,"expires_at":"2026-11-06T22:33:02Z"}],"available_count":1}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            XCTAssertEqual(error as? ReadFailure, .invalidPayload("Invalid credit reset_type: expected string"))
        }
    }

    func testAcceptedRedeemedCreditWithOtherResetTypeIsNotChecked() throws {
        let json = #"{"credits":[{"status":"redeemed","reset_type":"codex_other"}],"available_count":0}"#
        XCTAssertEqual(try CodexResetCreditsDecoder.decode(Data(json.utf8)), .available(expiries: []))
    }

    func testRejectedCountTwoWithOneAvailableCredit() {
        let json = #"{"credits":[{"status":"available","reset_type":"codex_rate_limits","is_supported_by_plan":true,"expires_at":"2026-11-06T22:33:02Z"}],"available_count":2}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(detail, "Invalid available_count: does not match the credits list")
        }
    }

    func testRejectedCountOneWithTwoAvailableCreditsOnePast() {
        let json = """
        {
          "credits": [
            {
              "status": "available",
              "reset_type": "codex_rate_limits",
              "is_supported_by_plan": true,
              "expires_at": "2020-01-01T00:00:00Z"
            },
            {
              "status": "available",
              "reset_type": "codex_rate_limits",
              "is_supported_by_plan": true,
              "expires_at": "2026-11-06T22:33:02Z"
            }
          ],
          "available_count": 1
        }
        """
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(detail, "Invalid available_count: does not match the credits list")
        }
    }

    // MARK: - Duplicate keys

    func testDuplicateKeysTwoIsSupportedByPlanInOneCredit() {
        let json = #"{"credits":[{"is_supported_by_plan":false,"is_supported_by_plan":true,"status":"available","reset_type":"codex_rate_limits","expires_at":"2026-11-06T22:33:02Z"}],"available_count":1}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(detail, "Invalid JSON: duplicate key")
        }
    }

    func testDuplicateKeysTwoStatusKeys() {
        let json = #"{"credits":[{"status":"redeemed","status":"available","reset_type":"codex_rate_limits","is_supported_by_plan":true,"expires_at":"2026-11-06T22:33:02Z"}],"available_count":1}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(detail, "Invalid JSON: duplicate key")
        }
    }

    func testDuplicateKeysTwoAvailableCountAtRoot() {
        let json = #"{"available_count":0,"available_count":1,"credits":[]}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(detail, "Invalid JSON: duplicate key")
        }
    }

    func testDuplicateKeysTwoCreditsAtRoot() {
        let json = #"{"credits":[],"credits":[],"available_count":0}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(detail, "Invalid JSON: duplicate key")
        }
    }

    func testDuplicateKeysPlainAndUnicodeEscape() {
        let json = #"{"credits":[],"available_count":0,"extra":{"status":"a","\u0073tatus":"b"}}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(detail, "Invalid JSON: duplicate key")
        }
    }

    func testDuplicateKeysInsideIgnoredObject() {
        let json = #"{"credits":[],"available_count":0,"ignored":{"foo":1,"foo":2}}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(detail, "Invalid JSON: duplicate key")
        }
    }

    func testDuplicateKeysComposedAndDecomposedInIgnoredObject() {
        let json = #"{"credits":[],"available_count":0,"ignored":{"\u00e9":1,"e\u0301":2}}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(detail, "Invalid JSON: duplicate key")
        }
    }

    // MARK: - Undecodable key

    func testUndecodableKeyHoldingUnpairedHighSurrogate() {
        let json = #"{"credits":[],"available_count":0,"extra":{"\ud800":1}}"#
        XCTAssertThrowsError(try CodexResetCreditsDecoder.decode(Data(json.utf8))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
            XCTAssertEqual(detail, "Invalid JSON key")
        }
    }
}
