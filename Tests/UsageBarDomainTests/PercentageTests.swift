import XCTest
@testable import UsageBarDomain

final class PercentageTests: XCTestCase {
    func testAcceptsTheRange() throws {
        XCTAssertEqual(try Percentage(used: 0).used, 0)
        XCTAssertEqual(try Percentage(used: 50).used, 50)
        XCTAssertEqual(try Percentage(used: 100).used, 100)
    }

    func testNormalisesNegativeZero() throws {
        let p = try Percentage(used: -0.0)
        XCTAssertEqual(p.used, 0)
        XCTAssertFalse(p.used.sign == .minus, "-0 must not survive into a gauge or a cache")
    }

    func testRejectsOutOfRangeAndNonFinite() {
        XCTAssertThrowsError(try Percentage(used: -0.1))
        XCTAssertThrowsError(try Percentage(used: 100.1))
        XCTAssertThrowsError(try Percentage(used: .nan)) { XCTAssertEqual($0 as? PercentageError, .notFinite) }
        XCTAssertThrowsError(try Percentage(used: .infinity)) { XCTAssertEqual($0 as? PercentageError, .notFinite) }
    }

    /// Antigravity reports quota REMAINING as a fraction in 0...1. Getting this
    /// backwards shows 100% used when 100% remains. Three orientations exist in
    /// the wild, so this conversion is tested at both ends and the middle.
    func testRemainingFractionConvertsToUsed() throws {
        XCTAssertEqual(try PercentageConversion.usedFromRemainingFraction(1.0).used, 0, accuracy: 1e-9)
        XCTAssertEqual(try PercentageConversion.usedFromRemainingFraction(0.5).used, 50, accuracy: 1e-9)
        XCTAssertEqual(try PercentageConversion.usedFromRemainingFraction(0.0).used, 100, accuracy: 1e-9)
    }

    /// The real values from Tests/Fixtures/antigravity-quota-summary.json.
    func testRemainingFractionMatchesTheCapturedFixtureValues() throws {
        XCTAssertEqual(try PercentageConversion.usedFromRemainingFraction(0.9598524).used, 4.01476, accuracy: 1e-5)
        XCTAssertEqual(try PercentageConversion.usedFromRemainingFraction(0.9796609).used, 2.03391, accuracy: 1e-5)
    }

    func testRejectsFractionsOutsideZeroToOne() {
        XCTAssertThrowsError(try PercentageConversion.usedFromRemainingFraction(1.5)) {
            XCTAssertEqual($0 as? PercentageError, .fractionOutOfRange(1.5))
        }
        XCTAssertThrowsError(try PercentageConversion.usedFromRemainingFraction(-0.5))
        XCTAssertThrowsError(try PercentageConversion.usedFromRemainingFraction(.nan))
    }

    func testEncodesAsABareNumber() throws {
        let data = try JSONEncoder().encode(try Percentage(used: 42.5))
        XCTAssertEqual(String(data: data, encoding: .utf8), "42.5")
    }

    /// Synthesised Codable would construct the value without passing the
    /// validating initialiser. A corrupt cache must fail the decode instead.
    func testDecodingRevalidates() throws {
        XCTAssertEqual(try JSONDecoder().decode(Percentage.self, from: Data("0".utf8)).used, 0)
        XCTAssertThrowsError(try JSONDecoder().decode(Percentage.self, from: Data("101".utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(Percentage.self, from: Data("-5".utf8)))
    }

    func testRoundTrips() throws {
        let original = try Percentage(used: 4.01476)
        let decoded = try JSONDecoder().decode(Percentage.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
    }
}
