import XCTest
@testable import UsageBarProviders

/// Pre-implementation gate for `docs/superpowers/plans/2026-09-02-antigravity-two-source-v8.md`.
///
/// The plan's gate requires that a bare `agy` child **we spawn ourselves, cold** strict-decodes to
/// four windows before any production code is written. Everything proven before 2026-09-02 came
/// from Mark's already-running agy launched with `--dangerously-skip-permissions`, so a child of
/// our own was unobserved. This pins the capture so the two-source claim rests on a test rather
/// than on a paragraph.
final class AgyColdSpawnCaptureTests: XCTestCase {
    private var coldCaptureData: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/antigravity-quota-summary-agy-cold.json")
        return try! Data(contentsOf: url)
    }

    func testColdSpawnedAgyStrictDecodesToFourWindows() throws {
        let reading = try AntigravityQuotaDecoder.decode(coldCaptureData)
        XCTAssertEqual(reading.windows.count, 4, "Cold-spawned agy must yield all four windows")
        let ids = Set(reading.windows.map(\.id.rawValue))
        XCTAssertEqual(ids.count, 4, "Window ids must be distinct")
        XCTAssertEqual(Set(reading.pools.map(\.pool.rawValue)).count, 2, "Two pools expected")
    }
}
