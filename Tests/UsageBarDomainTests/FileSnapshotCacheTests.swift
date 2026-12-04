import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class FileSnapshotCacheTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("usagebar-cache-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func snapshot(
        _ provider: ProviderID, used: Double = 4.01476, readAt: Double = 1_786_000_000.123,
        credits: CreditBalance? = nil
    ) throws -> ProviderSnapshot {
        ProviderSnapshot(
            provider: provider,
            reading: ProviderReading(
                windows: [
                    UsageWindow(
                        id: try WindowID(validating: "\(provider.rawValue).five-hour"),
                        pool: try QuotaPool(validating: "all"),
                        period: .session,
                        displayLabel: "5h",
                        used: try Percentage(used: used),
                        resetsAt: Date(timeIntervalSince1970: 1_787_000_000.5)
                    )
                ],
                pools: [QuotaPoolInfo(pool: try QuotaPool(validating: "all"), displayName: "All models")],
                credits: credits
            ),
            source: try SourceID(validating: "\(provider.rawValue).oauth.usage"),
            sourceDisplayName: "Test source",
            readAt: Date(timeIntervalSince1970: readAt)
        )
    }

    func testSurvivesARestart() throws {
        let cache = try FileSnapshotCache(directory: directory)
        try cache.save(try snapshot(.claude))

        let reopened = try FileSnapshotCache(directory: directory)
        let loaded = try XCTUnwrap(reopened.load(.claude))
        let window = try XCTUnwrap(loaded.windows.first)
        XCTAssertEqual(window.used.used, 4.01476, accuracy: 1e-9)
        XCTAssertEqual(loaded.readAt.timeIntervalSince1970, 1_786_000_000.123, accuracy: 1e-9)
    }

    /// The documented millisecond boundary, through the REAL store rather than a
    /// pre-rounded fixture: save an unrounded date, reopen, expect .123.
    func testTheStoreNormalisesAnUnroundedDateToMilliseconds() throws {
        let cache = try FileSnapshotCache(directory: directory)
        try cache.save(try snapshot(.claude, readAt: 1_786_000_000.123456))

        let reopened = try FileSnapshotCache(directory: directory)
        let loaded = try XCTUnwrap(reopened.load(.claude))
        XCTAssertEqual(loaded.readAt.timeIntervalSince1970, 1_786_000_000.123, accuracy: 1e-9)
    }

    /// Same-process and post-restart reads must agree, or a value would change
    /// under the UI at restart.
    func testTheLiveStoreAgreesWithTheReloadedOne() throws {
        let cache = try FileSnapshotCache(directory: directory)
        try cache.save(try snapshot(.claude, readAt: 1_786_000_000.123456))
        let live = try XCTUnwrap(cache.load(.claude))
        let reloaded = try XCTUnwrap(try FileSnapshotCache(directory: directory).load(.claude))
        XCTAssertEqual(live, reloaded)
    }

    func testACorruptProviderCacheDoesNotAffectOthers() throws {
        let cache = try FileSnapshotCache(directory: directory)
        try cache.save(try snapshot(.claude))
        try cache.save(try snapshot(.codex))
        try Data("{ not json".utf8).write(to: directory.appendingPathComponent("codex.json"))

        let reopened = try FileSnapshotCache(directory: directory)
        XCTAssertNil(reopened.load(.codex))
        XCTAssertNotNil(reopened.load(.claude))
    }

    func testAFileWhoseBodyClaimsAnotherProviderIsRejected() throws {
        let cache = try FileSnapshotCache(directory: directory)
        try cache.save(try snapshot(.antigravity))
        try CacheCoding.encoder().encode(try snapshot(.codex))
            .write(to: directory.appendingPathComponent("claude.json"))

        let reopened = try FileSnapshotCache(directory: directory)
        XCTAssertNil(reopened.load(.claude))
        XCTAssertNil(reopened.load(.codex))
        XCTAssertNotNil(reopened.load(.antigravity))
    }

    /// An out-of-range percentage must fail the decode rather than become a
    /// plausible gauge — Percentage's hand-written Codable, through a real file.
    func testACacheWithAnIllegalPercentageIsRejected() throws {
        let cache = try FileSnapshotCache(directory: directory)
        try cache.save(try snapshot(.claude))
        let url = directory.appendingPathComponent("claude.json")
        let text = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "4.01476", with: "140")
        try Data(text.utf8).write(to: url)

        XCTAssertNil(try FileSnapshotCache(directory: directory).load(.claude))
    }

    /// `Decimal(string:)` reads "12abc" as 12, so a cached balance the network decoder would refuse must not load
    /// either (Codex P1 on PR #7, 8 Oct 2026).
    func testACacheWithAMalformedCreditBalanceIsRejected() throws {
        let cache = try FileSnapshotCache(directory: directory)
        try cache.save(try snapshot(.codex, credits: .balance("514.4048152500")))
        try cache.save(try snapshot(.antigravity))
        let url = directory.appendingPathComponent("codex.json")
        let text = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "514.4048152500", with: "12abc")
        try Data(text.utf8).write(to: url)

        let reopened = try FileSnapshotCache(directory: directory)
        XCTAssertNil(reopened.load(.codex))
        XCTAssertNotNil(reopened.load(.antigravity))
    }

    func testFilesAre0600() throws {
        let cache = try FileSnapshotCache(directory: directory)
        try cache.save(try snapshot(.claude))
        let value = try FileManager.default
            .attributesOfItem(atPath: directory.appendingPathComponent("claude.json").path)[.posixPermissions]
        XCTAssertEqual(try XCTUnwrap(value as? NSNumber).int16Value, 0o600)
    }

    /// The cache is a debugging aid too. Opening it should show readable
    /// timestamps and no secrets.
    func testTheCacheFileIsReadableAndHoldsNoSecrets() throws {
        let cache = try FileSnapshotCache(directory: directory)
        try cache.save(try snapshot(.claude))
        let text = try String(contentsOf: directory.appendingPathComponent("claude.json"), encoding: .utf8)
        XCTAssertTrue(text.contains("2026-08-06T07:06:40.123Z"), "got \(text)")
        for forbidden in ["token", "bearer", "sk-ant", "fingerprint", "@"] {
            XCTAssertFalse(text.lowercased().contains(forbidden), "cache leaked \(forbidden)")
        }
    }

    func testInitialisationThrowsWhenDirectoryIsARegularFile() throws {
        try Data("regular file".utf8).write(to: directory)
        XCTAssertThrowsError(try FileSnapshotCache(directory: directory))
    }

    func testCacheFileWithDuplicateWindowIDsIsRejected() throws {
        let cache = try FileSnapshotCache(directory: directory)
        try cache.save(try snapshot(.claude))
        try cache.save(try snapshot(.antigravity))

        // Corrupt claude.json by duplicating its window so two windows have the same id
        let url = directory.appendingPathComponent("claude.json")
        let data = try Data(contentsOf: url)
        var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var windows = json["windows"] as! [[String: Any]]
        windows.append(windows[0]) // Duplicate window with identical id
        json["windows"] = windows
        let corruptedData = try JSONSerialization.data(withJSONObject: json)
        try corruptedData.write(to: url)

        // Reload via real cache initialization path
        let reopened = try FileSnapshotCache(directory: directory)
        XCTAssertNil(reopened.load(.claude), "Corrupted cache with duplicate window IDs must be rejected and treated as no cache")
        XCTAssertNotNil(reopened.load(.antigravity), "Valid cache file for other providers must continue to load")
    }

    private func snapshotWithDuplicateWindows(_ provider: ProviderID) throws -> ProviderSnapshot {
        let win = UsageWindow(
            id: try WindowID(validating: "\(provider.rawValue).five-hour"),
            pool: try QuotaPool(validating: "all"),
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 10.0),
            resetsAt: Date(timeIntervalSince1970: 1_787_000_000)
        )
        return ProviderSnapshot(
            provider: provider,
            reading: ProviderReading(windows: [win, win], pools: [QuotaPoolInfo(pool: try QuotaPool(validating: "all"), displayName: "All")]),
            source: try SourceID(validating: "\(provider.rawValue).test"),
            sourceDisplayName: "Test",
            readAt: Date(timeIntervalSince1970: 1_786_000_000)
        )
    }

    func testFirstRejectedDuplicateSaveSetsLastPersistError() throws {
        let cache = try FileSnapshotCache(directory: directory)
        XCTAssertNil(cache.lastPersistError())

        let badSnapshot = try snapshotWithDuplicateWindows(.claude)
        XCTAssertThrowsError(try cache.save(badSnapshot)) { error in
            guard case ReadFailure.invalidPayload = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
        }

        let lastErr = cache.lastPersistError()
        XCTAssertNotNil(lastErr, "lastPersistError must be populated on first rejected duplicate save")
        XCTAssertTrue(lastErr!.contains("duplicate window IDs"), "Error message must describe duplicate window IDs, got: \(lastErr!)")
    }

    func testRejectedDuplicateSaveFollowingEarlierFailureDoesNotReportStaleError() throws {
        let cache = try FileSnapshotCache(directory: directory)

        // Force an earlier unrelated failure by making the target file a directory
        let claudeURL = directory.appendingPathComponent("claude.json")
        try FileManager.default.createDirectory(at: claudeURL, withIntermediateDirectories: true)

        let validSnapshot = try snapshot(.claude)
        XCTAssertThrowsError(try cache.save(validSnapshot))
        let earlierError = try XCTUnwrap(cache.lastPersistError())
        XCTAssertFalse(earlierError.contains("duplicate window IDs"), "Earlier error must be unrelated")

        // Now attempt to save a snapshot with duplicate window IDs
        let badSnapshot = try snapshotWithDuplicateWindows(.antigravity)
        XCTAssertThrowsError(try cache.save(badSnapshot)) { error in
            guard case ReadFailure.invalidPayload = error else {
                return XCTFail("Expected invalidPayload, got \(error)")
            }
        }

        let currentError = try XCTUnwrap(cache.lastPersistError())
        XCTAssertNotEqual(currentError, earlierError, "Must not return the stale earlier error")
        XCTAssertTrue(currentError.contains("duplicate window IDs"), "Must report duplicate window IDs error, got: \(currentError)")
    }
}
