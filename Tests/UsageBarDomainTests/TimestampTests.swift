import XCTest
@testable import UsageBarDomain

final class TimestampTests: XCTestCase {
    /// Antigravity's real resetTime, from Tests/Fixtures/antigravity-quota-summary.json.
    /// A formatter with .withFractionalSeconds returns nil for this, so a
    /// single-configuration parser cannot read the live wire format.
    func testParsesAWholeSecondTimestamp() throws {
        let date = try ProviderTimestamp.parse("2026-08-25T00:42:22Z")
        XCTAssertEqual(date.timeIntervalSince1970, 1_787_618_542, accuracy: 0.001)
    }

    func testParsesAFractionalTimestamp() throws {
        let fractional = try ProviderTimestamp.parse("2026-08-25T00:42:22.500Z")
        let whole = try ProviderTimestamp.parse("2026-08-25T00:42:22Z")
        XCTAssertEqual(fractional.timeIntervalSince1970 - whole.timeIntervalSince1970, 0.5, accuracy: 1e-6)
    }

    /// Throws rather than returning nil. A bad reset timestamp must invalidate the
    /// whole read, not quietly remove a window.
    func testThrowsOnRubbish() {
        for bad in ["", "not a date", "2026-13-45T99:99:99Z"] {
            XCTAssertThrowsError(try ProviderTimestamp.parse(bad)) { error in
                XCTAssertEqual(error as? TimestampError, .unparseable(bad))
            }
        }
    }

    func testRoundingToMillisecondsIsExplicit() {
        let rounded = CacheDate.roundedToMilliseconds(Date(timeIntervalSince1970: 1_786_000_000.123456))
        XCTAssertEqual(rounded.timeIntervalSince1970, 1_786_000_000.123, accuracy: 1e-9)
    }

    func testARoundedDateSurvivesTheCacheCodersExactly() throws {
        struct Box: Codable, Equatable { let at: Date }
        let box = Box(at: CacheDate.roundedToMilliseconds(Date(timeIntervalSince1970: 1_786_000_000.123456)))
        let back = try CacheCoding.decoder().decode(Box.self, from: CacheCoding.encoder().encode(box))
        XCTAssertEqual(back, box)
    }

    /// The documented boundary: an UNROUNDED date loses sub-millisecond detail,
    /// deliberately, at the point of encoding.
    func testAnUnroundedDateIsNormalisedToMilliseconds() throws {
        struct Box: Codable { let at: Date }
        let data = try CacheCoding.encoder().encode(Box(at: Date(timeIntervalSince1970: 1_786_000_000.123456)))
        let back = try CacheCoding.decoder().decode(Box.self, from: data)
        XCTAssertEqual(back.at.timeIntervalSince1970, 1_786_000_000.123, accuracy: 1e-9)
    }

    func testTheCacheWireFormatIsReadable() throws {
        struct Box: Codable { let at: Date }
        let data = try CacheCoding.encoder().encode(Box(at: Date(timeIntervalSince1970: 1_786_000_000.123)))
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.contains("2026-08-06T07:06:40.123Z"), "got \(text)")
    }

    func testDecodingAnUnparseableDateFails() {
        struct Box: Codable { let at: Date }
        XCTAssertThrowsError(
            try CacheCoding.decoder().decode(Box.self, from: Data(#"{"at":"rubbish"}"#.utf8))
        )
    }
}
