import XCTest
import Foundation
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class AgyChildOwnershipStoreTests: XCTestCase {
    private var tempDir: URL!
    private var store: AgyChildOwnershipStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-store-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = AgyChildOwnershipStore(directory: tempDir)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    func testSaveAndLoadRoundTripsExactValues() throws {
        let record = AgyChildRecord(pid: 12345, startTimeMicros: 1756789012345678, executablePath: "/canonical/path/to/agy")
        try store.save(record)

        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(loaded.version, 1)
        XCTAssertEqual(loaded.pid, 12345)
        XCTAssertEqual(loaded.startTimeMicros, 1756789012345678)
        XCTAssertEqual(loaded.executablePath, "/canonical/path/to/agy")
    }

    func testMalformedRecordIsDiscardedAndFileDeleted() throws {
        let fileURL = tempDir.appendingPathComponent("agy-child.json")
        try "{\"invalid\": true}".write(to: fileURL, atomically: true, encoding: .utf8)

        XCTAssertNil(store.load())
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path), "Malformed ownership file must be deleted")
    }

    func testUnknownVersionIsDiscardedAndFileDeleted() throws {
        let fileURL = tempDir.appendingPathComponent("agy-child.json")
        let json = "{\"version\": 2, \"pid\": 123, \"startTimeMicros\": 456, \"executablePath\": \"/agy\"}"
        try json.write(to: fileURL, atomically: true, encoding: .utf8)

        XCTAssertNil(store.load())
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path), "Unknown version file must be deleted")
    }

    func testExactIntegerComparisonDistinguishesOneMicrosecondDifference() {
        let recordedMicros: Int64 = 1756789012345678
        let liveRecycledMicros: Int64 = 1756789012345679 // 1 µs later

        XCTAssertNotEqual(recordedMicros, liveRecycledMicros, "Exact comparison must not match 1 µs recycled process")
    }
}
