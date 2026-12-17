import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders

/// `UsageWindow.length`, the window's whole length, which places the popover's pace tick. Plan:
/// `docs/superpowers/plans/2026-12-14-pace-tick-and-codex-untouched.md`, task T2.
final class WindowLengthTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let geminiPool = try! QuotaPool(validating: "gemini")
    private let gemini5h = try! WindowID(validating: "antigravity.gemini-5h")

    /// The 25 Nov 2026 capture: untouched buckets with no resetTime beside dated ones.
    private var untouched3pFixtureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/antigravity-quota-summary-untouched-3p.json")
        return try! Data(contentsOf: url)
    }

    private func dated(length: TimeInterval?) throws -> UsageWindow {
        UsageWindow(id: gemini5h, pool: geminiPool, period: .session, displayLabel: "5h",
                    used: try Percentage(used: 12), resetsAt: now.addingTimeInterval(3600), length: length)
    }

    private func roundTrip(_ window: UsageWindow) throws -> UsageWindow {
        try CacheCoding.decoder().decode(UsageWindow.self, from: try CacheCoding.encoder().encode(window))
    }

    /// Asserts that `json` fails to decode as a corrupt window, with `message`, at the `length` key.
    private func assertCorruptLength(_ json: String, message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try CacheCoding.decoder().decode(UsageWindow.self, from: Data(json.utf8)), file: file, line: line) { error in
            guard case DecodingError.dataCorrupted(let context) = error else {
                XCTFail("Expected dataCorrupted, got \(error)", file: file, line: line)
                return
            }
            XCTAssertEqual(context.debugDescription, message, file: file, line: line)
            XCTAssertEqual(context.codingPath.last?.stringValue, "length", file: file, line: line)
        }
    }

    func testLengthRoundTripsOnDatedAndUntouchedWindows() throws {
        let datedWindow = try dated(length: 18_000)
        XCTAssertEqual(try roundTrip(datedWindow).length, 18_000)

        // The untouched path returns early in the decoder, so it needs the key read too.
        let untouched = UsageWindow.untouched(id: gemini5h, pool: geminiPool, period: .session, displayLabel: "5h",
                                              length: 18_000)
        XCTAssertEqual(try roundTrip(untouched).length, 18_000)
        XCTAssertEqual(try roundTrip(untouched), untouched)
    }

    func testUnknownLengthWritesNoKeyAndOldStoredFormDecodesAsUnknown() throws {
        let data = try CacheCoding.encoder().encode(try dated(length: nil))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertFalse(object.keys.contains("length"), "an unknown length writes no key, not null")
        XCTAssertNil(try CacheCoding.decoder().decode(UsageWindow.self, from: data).length)

        // The form every window was stored in before 14 Dec 2026, written out here rather than by today's encoder.
        let old = #"{"id":"antigravity.gemini-5h","pool":"gemini","period":"session","displayLabel":"5h","used":12,"resetsAt":"2026-09-21T14:13:20Z","semantics":"fixedBoundary"}"#
        XCTAssertNil(try CacheCoding.decoder().decode(UsageWindow.self, from: Data(old.utf8)).length)
    }

    func testStoredLengthMustBeAboveZeroOnBothPaths() {
        let base = #""id":"antigravity.gemini-5h","pool":"gemini","period":"session","displayLabel":"5h""#
        let datedPath = #"\#(base),"used":12,"resetsAt":"2026-09-21T14:13:20Z","semantics":"fixedBoundary""#
        let untouchedPath = #"\#(base),"used":0,"semantics":"idleRolling""#
        for fields in [datedPath, untouchedPath] {
            assertCorruptLength(#"{\#(fields),"length":null}"#, message: "Window antigravity.gemini-5h length is null")
            assertCorruptLength(#"{\#(fields),"length":0}"#, message: "Window antigravity.gemini-5h length is 0.0")
            assertCorruptLength(#"{\#(fields),"length":-1}"#, message: "Window antigravity.gemini-5h length is -1.0")
        }
    }

    func testClaudeWindowsCarryTheLengthTheirNamesGive() throws {
        let used = try Percentage(used: 10)
        XCTAssertEqual(try ClaudeUsageDecoder.makeWindow(id: "claude.five-hour", used: used, resetsAt: now).length, 18_000)
        XCTAssertEqual(try ClaudeUsageDecoder.makeWindow(id: "claude.seven-day", used: used, resetsAt: now).length, 604_800)
        let scoped = "claude.scoped." + String(repeating: "a", count: 40) + ".weekly"
        XCTAssertEqual(try ClaudeUsageDecoder.makeScopedWindow(id: scoped, used: used, resetsAt: now).length, 604_800)
    }

    func testEveryAntigravityWindowCarriesItsPeriodsLength() throws {
        let reading = try AntigravityQuotaDecoder.decode(untouched3pFixtureData)
        let untouched = reading.windows.filter { $0.resetsAt == nil }
        let dated = reading.windows.filter { $0.resetsAt != nil }
        XCTAssertFalse(untouched.isEmpty, "the fixture has untouched windows")
        XCTAssertFalse(dated.isEmpty, "the fixture has dated windows, each rebuilt by the payload idle rule")
        for window in reading.windows {
            XCTAssertEqual(window.length, window.period == .session ? 18_000 : 604_800, window.id.rawValue)
        }
    }
}
