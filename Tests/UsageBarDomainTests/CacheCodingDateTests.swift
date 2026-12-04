import XCTest
@testable import UsageBarDomain

private struct DateBox: Codable {
    let date: Date
}

final class CacheCodingDateTests: XCTestCase {
    func testFastPathMatchesProviderTimestampBitForBit() throws {
        let encoder = CacheCoding.encoder()
        let decoder = CacheCoding.decoder()

        // 1. Five boundary seconds: 1790556142, 1700000000, 1577836800, 1924991999, 1756000799
        let bases = [1790556142, 1700000000, 1577836800, 1924991999, 1756000799]
        for base in bases {
            for ms in 0..<1000 {
                let date = Date(timeIntervalSince1970: (Double(base) * 1000 + Double(ms)) / 1000)
                let data = try encoder.encode(DateBox(date: date))
                let decoded = try decoder.decode(DateBox.self, from: data)
                let text = try JSONDecoder().decode([String: String].self, from: data)["date"]!
                let ref = try ProviderTimestamp.parse(text)
                XCTAssertEqual(
                    decoded.date.timeIntervalSinceReferenceDate,
                    ref.timeIntervalSinceReferenceDate,
                    "Mismatch for \(text)"
                )
            }
        }

        // 2. Linear congruential sequence from 5-exact-writer-shape-parser.swift (20,000 dates):
        // 20,000 instead of 200,000 to keep the unit test fast (~6s vs ~95s in debug);
        // the full 1,008,000-date sweep is recorded in decode-timing/RESULTS.txt, so this test
        // only needs enough to catch a regression.
        // x = x &* 6364136223846793005 &+ 1442695040888963407
        // msEpoch = 1_577_836_800_000 + Int64(x >> 20) % 347_155_200_000
        var x: UInt64 = 0x9E3779B97F4A7C15
        for _ in 0..<20_000 {
            x = x &* 6364136223846793005 &+ 1442695040888963407
            let msEpoch = 1_577_836_800_000 + Int64(x >> 20) % 347_155_200_000
            let date = Date(timeIntervalSince1970: Double(msEpoch) / 1000)
            let data = try encoder.encode(DateBox(date: date))
            let decoded = try decoder.decode(DateBox.self, from: data)
            let text = try JSONDecoder().decode([String: String].self, from: data)["date"]!
            let ref = try ProviderTimestamp.parse(text)
            XCTAssertEqual(
                decoded.date.timeIntervalSinceReferenceDate,
                ref.timeIntervalSinceReferenceDate,
                "Mismatch for \(text)"
            )
        }
    }

    func testCodexReproducedStringDecodesToTheOldValue() throws {
        let text = "2026-09-28T00:42:22.002Z"
        let json = "{\"date\":\"\(text)\"}".data(using: .utf8)!
        let decoded = try CacheCoding.decoder().decode(DateBox.self, from: json)
        let ref = try ProviderTimestamp.parse(text)
        XCTAssertEqual(decoded.date.timeIntervalSinceReferenceDate, ref.timeIntervalSinceReferenceDate)
    }

    func testWholeSecondShapeTakesTheOldPath() throws {
        let text = "2026-08-25T00:42:22Z"
        let json = "{\"date\":\"\(text)\"}".data(using: .utf8)!
        let decoded = try CacheCoding.decoder().decode(DateBox.self, from: json)
        let ref = try ProviderTimestamp.parse(text)
        XCTAssertEqual(decoded.date.timeIntervalSinceReferenceDate, ref.timeIntervalSinceReferenceDate)
    }

    func testDatesOutsideTheFastPathYearsBehaveExactlyAsToday() throws {
        let strings = [
            "1500-03-01T00:00:00.000Z",
            "1582-10-04T00:00:00.000Z",
            "0001-01-01T00:00:00.000Z",
            "1969-12-31T23:59:59.999Z",
            "2100-01-01T00:00:00.000Z",
            "1970-01-01T00:00:00.000Z",
            "2099-12-31T23:59:59.999Z"
        ]
        for s in strings {
            let json = "{\"date\":\"\(s)\"}".data(using: .utf8)!
            let decoded = try CacheCoding.decoder().decode(DateBox.self, from: json)
            let ref = try ProviderTimestamp.parse(s)
            XCTAssertEqual(decoded.date.timeIntervalSinceReferenceDate, ref.timeIntervalSinceReferenceDate, "Mismatch for \(s)")
        }
    }

    func testOutOfRangeFieldsBehaveExactlyAsToday() throws {
        let strings = [
            "2026-02-30T00:00:00.000Z",
            "2026-09-28T24:00:00.000Z",
            "2026-09-28T00:60:00.000Z",
            "2026-09-28T00:00:60.000Z",
            "2026-13-01T00:00:00.000Z"
        ]
        for s in strings {
            let json = "{\"date\":\"\(s)\"}".data(using: .utf8)!
            let refResult: Result<Date, Error> = Result { try ProviderTimestamp.parse(s) }
            let decoderResult: Result<DateBox, Error> = Result { try CacheCoding.decoder().decode(DateBox.self, from: json) }

            switch (refResult, decoderResult) {
            case (.success(let refDate), .success(let box)):
                XCTAssertEqual(box.date.timeIntervalSinceReferenceDate, refDate.timeIntervalSinceReferenceDate, "Mismatch for \(s)")
            case (.failure, .failure(let error)):
                guard case DecodingError.dataCorrupted = error else {
                    XCTFail("Expected DecodingError.dataCorrupted for \(s), got \(error)")
                    continue
                }
            case (.success(let refDate), .failure(let err)):
                XCTFail("ProviderTimestamp succeeded with \(refDate) but decoder failed with \(err) for \(s)")
            case (.failure(let err), .success(let box)):
                XCTFail("ProviderTimestamp threw \(err) but decoder succeeded with \(box.date) for \(s)")
            }
        }
    }

    func testUnparseableDateIsDataCorrupted() throws {
        let json = "{\"date\":\"not-a-date\"}".data(using: .utf8)!
        XCTAssertThrowsError(try CacheCoding.decoder().decode(DateBox.self, from: json)) { error in
            guard case DecodingError.dataCorrupted(let context) = error else {
                XCTFail("Expected DecodingError.dataCorrupted, got \(error)")
                return
            }
            XCTAssertTrue(context.debugDescription.contains("unparseable date: not-a-date"), "Description was: \(context.debugDescription)")
        }
    }
}
