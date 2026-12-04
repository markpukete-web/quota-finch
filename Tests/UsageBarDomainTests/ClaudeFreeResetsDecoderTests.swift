import Foundation
import XCTest
import UsageBarDomain
@testable import UsageBarProviders

final class ClaudeFreeResetsDecoderTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-10-10T01:34:37Z")! // 2026-10-10T01:34:37Z
    private let expiryDate = Date(timeIntervalSince1970: 1792684800) // 2026-10-22T16:00:00Z
    private let startStr = "2026-10-01T00:00:00Z"
    private let expiryStr = "2026-10-22T16:00:00Z"
    private let iso8601Formatter = ISO8601DateFormatter()

    private func makePayload(
        eligible: Bool = true,
        grants: [[String: Any]]? = nil,
        extraBlock: [String: Any]? = nil
    ) -> Data {
        var ember: [String: Any] = ["eligible": eligible]
        if let grants = grants {
            ember["grants"] = grants
        }
        if let extra = extraBlock {
            for (k, v) in extra {
                ember[k] = v
            }
        }
        let dict: [String: Any] = ["cedar_ember": ember]
        return try! JSONSerialization.data(withJSONObject: dict)
    }

    private func makeValidGrant(
        paused: Bool = false,
        resetsLeft: Any = 1,
        startsAt: Any = "2026-10-01T00:00:00Z",
        endsAt: Any = "2026-10-22T16:00:00Z",
        type: Any = "full",
        extra: [String: Any]? = nil
    ) -> [String: Any] {
        var g: [String: Any] = [
            "paused": paused,
            "resets_left": resetsLeft,
            "starts_at": startsAt,
            "ends_at": endsAt,
            "type": type
        ]
        if let extra = extra {
            for (k, v) in extra {
                g[k] = v
            }
        }
        return g
    }

    // MARK: - Fixture

    func testFixtureDecodesToAvailable() throws {
        let fixtureUrl = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/claude-desktop-usage-free-reset.json")
        let fixtureData = try Data(contentsOf: fixtureUrl)
        let result = ClaudeFreeResetsDecoder.decode(fixtureData, now: now)
        XCTAssertEqual(result, .available(expiries: [expiryDate]))
    }

    // MARK: - Accepted

    func testAcceptedEmptyGrantsGivesEmptyAvailable() {
        let data = makePayload(grants: [])
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .available(expiries: []))
    }

    func testAcceptedResetsLeftZeroGivesEmptyAvailable() {
        let grant = makeValidGrant(resetsLeft: 0)
        let data = makePayload(grants: [grant])
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .available(expiries: []))
    }

    func testAcceptedPausedGrantReadsNothingElse() {
        // A paused grant with resets_left: 1, type: "x" and no ends_at gives .available([]). Nothing else in it is read.
        let grant: [String: Any] = [
            "paused": true,
            "resets_left": 1,
            "type": "x"
        ]
        let data = makePayload(grants: [grant])
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .available(expiries: []))
    }

    func testAcceptedStartsAtBoundary() {
        // starts_at one second after now gives .available([])
        let startsAfter = iso8601Formatter.string(from: now.addingTimeInterval(1))
        let grantFuture = makeValidGrant(startsAt: startsAfter)
        let dataFuture = makePayload(grants: [grantFuture])
        XCTAssertEqual(ClaudeFreeResetsDecoder.decode(dataFuture, now: now), .available(expiries: []))

        // starts_at equal to now is counted
        let startsAtNow = iso8601Formatter.string(from: now)
        let grantNow = makeValidGrant(startsAt: startsAtNow)
        let dataNow = makePayload(grants: [grantNow])
        XCTAssertEqual(ClaudeFreeResetsDecoder.decode(dataNow, now: now), .available(expiries: [expiryDate]))
    }

    func testAcceptedResetsLeftTwoGivesDateTwice() {
        let grant = makeValidGrant(resetsLeft: 2)
        let data = makePayload(grants: [grant])
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .available(expiries: [expiryDate, expiryDate]))
    }

    func testAcceptedTwoGrantsComeBackInListedOrder() {
        let laterDate = expiryDate.addingTimeInterval(86400)
        let laterStr = iso8601Formatter.string(from: laterDate)
        let grant1 = makeValidGrant(endsAt: laterStr)
        let grant2 = makeValidGrant(endsAt: expiryStr)
        let data = makePayload(grants: [grant1, grant2])
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, FreeResets.available(expiries: [laterDate, expiryDate]))
    }

    func testAcceptedEndsAtBeforeNowIsKept() {
        let pastDate = now.addingTimeInterval(-3600)
        let pastStr = iso8601Formatter.string(from: pastDate)
        let grant = makeValidGrant(endsAt: pastStr)
        let data = makePayload(grants: [grant])
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, FreeResets.available(expiries: [pastDate]))
    }

    func testAcceptedUnknownKeysIgnored() {
        let grant = makeValidGrant(extra: ["unknown_grant_key": "foo", "numeric_val": 42])
        let data = makePayload(grants: [grant], extraBlock: ["unknown_block_key": "bar", "flag": true])
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .available(expiries: [expiryDate]))
    }

    func testAcceptedTimestampsWithoutFractionalSecondsAndMicrosecondsBothParse() {
        // Without fractional seconds: "2026-10-22T16:00:00Z"
        let grantNoFraction = makeValidGrant(endsAt: "2026-10-22T16:00:00Z")
        let data1 = makePayload(grants: [grantNoFraction])
        XCTAssertEqual(ClaudeFreeResetsDecoder.decode(data1, now: now), .available(expiries: [expiryDate]))

        // With microseconds: "2026-10-22T16:00:00.123456Z"
        let grantMicro = makeValidGrant(endsAt: "2026-10-22T16:00:00.123456Z")
        let data2 = makePayload(grants: [grantMicro])
        let expectedMicro = Date(timeIntervalSince1970: 1792684800.123456)
        if case .available(let expiries) = ClaudeFreeResetsDecoder.decode(data2, now: now) {
            XCTAssertEqual(expiries.count, 1)
            XCTAssertEqual(expiries[0].timeIntervalSince1970, expectedMicro.timeIntervalSince1970, accuracy: 0.001)
        } else {
            XCTFail("Expected .available with microseconds")
        }
    }

    // MARK: - Not Eligible

    func testNotEligibleWithOneGrantThatWouldCountGivesNotEligible() {
        let grant = makeValidGrant()
        let data = makePayload(eligible: false, grants: [grant])
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.notEligibleDetail))
    }

    func testNotEligibleWithNoGrantsKeyGivesNotEligible() {
        let data = makePayload(eligible: false, grants: nil)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.notEligibleDetail))
    }

    // MARK: - Rejections

    func testRejectsBodyNotJSON() {
        let data = Data("not json".utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidJSONDetail))
    }

    func testRejectsBodyRootAnArray() {
        let data = Data("[]".utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidJSONDetail))
    }

    func testRejectsCedarEmberAbsent() {
        let data = Data("{}".utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidCedarEmberMissingDetail))
    }

    func testRejectsCedarEmberNull() {
        let data = Data(#"{"cedar_ember": null}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidCedarEmberMissingDetail))
    }

    func testRejectsCedarEmberAnArray() {
        let data = Data(#"{"cedar_ember": []}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidCedarEmberNotAnObjectDetail))
    }

    func testRejectsEligibleMissing() {
        let data = Data(#"{"cedar_ember": {"grants": []}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidCedarEmberEligibleDetail))
    }

    func testRejectsEligibleIntegerOne() {
        let data = Data(#"{"cedar_ember": {"eligible": 1, "grants": []}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidCedarEmberEligibleDetail))
    }

    func testRejectsEligibleStringTrue() {
        let data = Data(#"{"cedar_ember": {"eligible": "true", "grants": []}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidCedarEmberEligibleDetail))
    }

    func testRejectsGrantsMissing() {
        let data = Data(#"{"cedar_ember": {"eligible": true}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidCedarEmberGrantsDetail))
    }

    func testRejectsGrantsAnObject() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": {}}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidCedarEmberGrantsDetail))
    }

    func testRejectsGrantAString() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": ["invalid"]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantDetail))
    }

    func testRejectsPausedMissing() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"resets_left": 1, "starts_at": "2026-10-01T00:00:00Z", "ends_at": "2026-10-22T16:00:00Z", "type": "full"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantPausedDetail))
    }

    func testRejectsPausedIntegerZero() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": 0, "resets_left": 1, "starts_at": "2026-10-01T00:00:00Z", "ends_at": "2026-10-22T16:00:00Z", "type": "full"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantPausedDetail))
    }

    func testRejectsResetsLeftMissing() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "starts_at": "2026-10-01T00:00:00Z", "ends_at": "2026-10-22T16:00:00Z", "type": "full"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantResetsLeftDetail))
    }

    func testRejectsResetsLeftNegative() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": -1, "starts_at": "2026-10-01T00:00:00Z", "ends_at": "2026-10-22T16:00:00Z", "type": "full"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantResetsLeftDetail))
    }

    func testRejectsResetsLeftFractional() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": 1.5, "starts_at": "2026-10-01T00:00:00Z", "ends_at": "2026-10-22T16:00:00Z", "type": "full"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantResetsLeftDetail))
    }

    func testRejectsResetsLeftBoolean() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": true, "starts_at": "2026-10-01T00:00:00Z", "ends_at": "2026-10-22T16:00:00Z", "type": "full"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantResetsLeftDetail))
    }

    func testRejectsResetsLeftString() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": "1", "starts_at": "2026-10-01T00:00:00Z", "ends_at": "2026-10-22T16:00:00Z", "type": "full"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantResetsLeftDetail))
    }

    func testRejectsStartsAtMissing() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": 1, "ends_at": "2026-10-22T16:00:00Z", "type": "full"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantStartsAtDetail))
    }

    func testRejectsStartsAtNull() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": 1, "starts_at": null, "ends_at": "2026-10-22T16:00:00Z", "type": "full"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantStartsAtDetail))
    }

    func testRejectsStartsAtInvalidString() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": 1, "starts_at": "soon", "ends_at": "2026-10-22T16:00:00Z", "type": "full"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantStartsAtDetail))
    }

    func testRejectsEndsAtMissing() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": 1, "starts_at": "2026-10-01T00:00:00Z", "type": "full"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantEndsAtDetail))
    }

    func testRejectsEndsAtNull() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": 1, "starts_at": "2026-10-01T00:00:00Z", "ends_at": null, "type": "full"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantEndsAtDetail))
    }

    func testRejectsEndsAtInvalidString() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": 1, "starts_at": "2026-10-01T00:00:00Z", "ends_at": "later", "type": "full"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantEndsAtDetail))
    }

    func testRejectsTypeMissing() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": 1, "starts_at": "2026-10-01T00:00:00Z", "ends_at": "2026-10-22T16:00:00Z"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantTypeDetail))
    }

    func testRejectsTypeInteger() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": 1, "starts_at": "2026-10-01T00:00:00Z", "ends_at": "2026-10-22T16:00:00Z", "type": 4}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidGrantTypeDetail))
    }

    func testRejectsTypeFiveHour() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": 1, "starts_at": "2026-10-01T00:00:00Z", "ends_at": "2026-10-22T16:00:00Z", "type": "five_hour"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.unsupportedGrantTypeDetail))
        if case .unreadable(let detail) = result {
            XCTAssertFalse(detail.contains("five_hour"), "Detail must not echo unrecognized type")
        }
    }

    func testRejectsCountResetsLeft21() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": 21, "starts_at": "2026-10-01T00:00:00Z", "ends_at": "2026-10-22T16:00:00Z", "type": "full"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.unsupportedResetCountDetail))
    }

    func testRejectsCountTwoGrants10And11() {
        let g1 = makeValidGrant(resetsLeft: 10)
        let g2 = makeValidGrant(resetsLeft: 11)
        let data = makePayload(grants: [g1, g2])
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.unsupportedResetCountDetail))
    }

    func testRejectsCountResetsLeft1e300DoesNotTrap() {
        let data = Data(#"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": 1e300, "starts_at": "2026-10-01T00:00:00Z", "ends_at": "2026-10-22T16:00:00Z", "type": "full"}]}}"#.utf8)
        let result = ClaudeFreeResetsDecoder.decode(data, now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.unsupportedResetCountDetail))
    }

    // MARK: - Duplicate Keys

    func testRejectsDuplicateEligible() {
        let jsonStr = #"{"cedar_ember": {"eligible": false, "eligible": true, "grants": []}}"#
        let result = ClaudeFreeResetsDecoder.decode(Data(jsonStr.utf8), now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidJSONDuplicateKeyDetail))
    }

    func testRejectsDuplicatePausedInOneGrant() {
        let jsonStr = #"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "paused": true, "resets_left": 1, "starts_at": "2026-10-01T00:00:00Z", "ends_at": "2026-10-22T16:00:00Z", "type": "full"}]}}"#
        let result = ClaudeFreeResetsDecoder.decode(Data(jsonStr.utf8), now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidJSONDuplicateKeyDetail))
    }

    func testRejectsDuplicateResetsLeftInOneGrant() {
        let jsonStr = #"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": 1, "resets_left": 2, "starts_at": "2026-10-01T00:00:00Z", "ends_at": "2026-10-22T16:00:00Z", "type": "full"}]}}"#
        let result = ClaudeFreeResetsDecoder.decode(Data(jsonStr.utf8), now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidJSONDuplicateKeyDetail))
    }

    func testRejectsDuplicateGrants() {
        let jsonStr = #"{"cedar_ember": {"eligible": true, "grants": [], "grants": []}}"#
        let result = ClaudeFreeResetsDecoder.decode(Data(jsonStr.utf8), now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidJSONDuplicateKeyDetail))
    }

    func testRejectsDuplicateCedarEmberAtRoot() {
        let jsonStr = #"{"cedar_ember": {"eligible": true, "grants": []}, "cedar_ember": {"eligible": true, "grants": []}}"#
        let result = ClaudeFreeResetsDecoder.decode(Data(jsonStr.utf8), now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidJSONDuplicateKeyDetail))
    }

    func testRejectsDuplicateKeyWithUnicodeEscape() {
        let jsonStr = #"{"cedar_ember": {"eligible": true, "\u0065ligible": true, "grants": []}}"#
        let result = ClaudeFreeResetsDecoder.decode(Data(jsonStr.utf8), now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidJSONDuplicateKeyDetail))
    }

    // Codex P2 on PR #14: the shared scanner checks number length only where a caller asks, and this decoder reads
    // `resets_left` as a double, so it does not ask. A long exact 1 is still one reset.
    func testLongNumberIsNotRefusedForLength() {
        let resetsLeft = "1." + String(repeating: "0", count: 30)
        let jsonStr = #"{"cedar_ember": {"eligible": true, "grants": [{"paused": false, "resets_left": \#(resetsLeft), "starts_at": "2026-10-01T00:00:00Z", "ends_at": "2026-10-22T16:00:00Z", "type": "full"}]}}"#
        let result = ClaudeFreeResetsDecoder.decode(Data(jsonStr.utf8), now: now)
        XCTAssertEqual(result, .available(expiries: [expiryDate]))
    }

    func testRejectsMalformedKeyEscape() {
        let jsonStr = #"{"cedar_ember": {"\uZZZZ": true, "eligible": true, "grants": []}}"#
        let result = ClaudeFreeResetsDecoder.decode(Data(jsonStr.utf8), now: now)
        XCTAssertEqual(result, .unreadable(ClaudeFreeResetsDecoder.invalidJSONKeyDetail))
    }

    // MARK: - Sol Findings Tests

    func testSameKeyInTwoDifferentGrantObjectsIsAccepted() {
        // Sol F2: The same key in two different grant objects is accepted.
        let jsonStr = """
        {
          "cedar_ember": {
            "eligible": true,
            "grants": [
              {
                "paused": false,
                "resets_left": 1,
                "starts_at": "2026-10-01T00:00:00Z",
                "ends_at": "2026-10-22T16:00:00Z",
                "type": "full"
              },
              {
                "paused": false,
                "resets_left": 1,
                "starts_at": "2026-10-01T00:00:00Z",
                "ends_at": "2026-10-22T16:00:00Z",
                "type": "full"
              }
            ]
          }
        }
        """
        let result = ClaudeFreeResetsDecoder.decode(Data(jsonStr.utf8), now: now)
        XCTAssertEqual(result, .available(expiries: [expiryDate, expiryDate]))
    }

    func testCountAgainstStartFutureGrantIgnoredForCap() {
        // Sol F3: Count against start: one current grant of 1 plus a grant of 21 that starts one second
        // after now gives the one date. That future grant alone gives .available([]).
        let futureStart = iso8601Formatter.string(from: now.addingTimeInterval(1))
        let grantCurrent = makeValidGrant(resetsLeft: 1)
        let grantFuture21 = makeValidGrant(resetsLeft: 21, startsAt: futureStart)

        let dataBoth = makePayload(grants: [grantCurrent, grantFuture21])
        XCTAssertEqual(ClaudeFreeResetsDecoder.decode(dataBoth, now: now), .available(expiries: [expiryDate]))

        let dataFutureOnly = makePayload(grants: [grantFuture21])
        XCTAssertEqual(ClaudeFreeResetsDecoder.decode(dataFutureOnly, now: now), .available(expiries: []))
    }

    func testEveryDecoderDetailIsInFixedDetails() {
        let details = [
            ClaudeFreeResetsDecoder.invalidJSONDuplicateKeyDetail,
            ClaudeFreeResetsDecoder.invalidJSONKeyDetail,
            ClaudeFreeResetsDecoder.invalidJSONDetail,
            ClaudeFreeResetsDecoder.invalidCedarEmberMissingDetail,
            ClaudeFreeResetsDecoder.invalidCedarEmberNotAnObjectDetail,
            ClaudeFreeResetsDecoder.invalidCedarEmberEligibleDetail,
            ClaudeFreeResetsDecoder.notEligibleDetail,
            ClaudeFreeResetsDecoder.invalidCedarEmberGrantsDetail,
            ClaudeFreeResetsDecoder.invalidGrantDetail,
            ClaudeFreeResetsDecoder.invalidGrantPausedDetail,
            ClaudeFreeResetsDecoder.invalidGrantResetsLeftDetail,
            ClaudeFreeResetsDecoder.invalidGrantStartsAtDetail,
            ClaudeFreeResetsDecoder.invalidGrantEndsAtDetail,
            ClaudeFreeResetsDecoder.invalidGrantTypeDetail,
            ClaudeFreeResetsDecoder.unsupportedGrantTypeDetail,
            ClaudeFreeResetsDecoder.unsupportedResetCountDetail
        ]
        for detail in details {
            XCTAssertTrue(ClaudeFreeResetsDecoder.fixedDetails.contains(detail), "Detail '\(detail)' must be in fixedDetails")
        }
    }
}
