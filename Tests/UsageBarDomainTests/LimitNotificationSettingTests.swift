import XCTest
import Foundation
@testable import UsageBarDomain
@testable import UsageBarRuntime

/// Plan `docs/superpowers/plans/2026-12-12-reset-notification.md`, "Tests, red first", the setting tests.
final class LimitNotificationSettingTests: XCTestCase {
    private var scratch: ScratchDefaults!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        scratch = try ScratchDefaults()
        defaults = scratch.defaults
    }

    override func tearDown() {
        scratch?.remove()
        scratch = nil
        defaults = nil
        super.tearDown()
    }

    private func key(_ provider: ProviderID, _ window: String, _ band: MenuBarAttentionBand) throws -> LimitNotificationKey {
        LimitNotificationKey(provider: provider, window: try WindowID(validating: window), band: band)
    }

    func testSwitchIsOnWhenAbsentOrNotABool() {
        XCTAssertTrue(LimitNotificationSetting.isEnabled(defaults))
        defaults.set("off", forKey: LimitNotificationSetting.enabledKey)
        XCTAssertTrue(LimitNotificationSetting.isEnabled(defaults))
        LimitNotificationSetting.setEnabled(false, in: defaults)
        XCTAssertFalse(LimitNotificationSetting.isEnabled(defaults))
    }

    func testRecordsRoundTripAndTheSavedFormIsAsDocumented() throws {
        let low = try key(.claude, "claude.five-hour", .low)
        let exhausted = try key(.codex, "codex.secondary", .exhausted)
        let records = [
            low: LimitNotificationRecord(reset: Date(timeIntervalSince1970: 2_000_000.5), used: 86),
            exhausted: LimitNotificationRecord(reset: Date(timeIntervalSince1970: 3_000_000), used: 100),
        ]
        LimitNotificationSetting.writeRecords(records, to: defaults)

        let saved = try XCTUnwrap(defaults.dictionary(forKey: LimitNotificationSetting.recordsKey) as? [String: [String: Double]])
        XCTAssertEqual(saved, [
            "claude|claude.five-hour|low": ["reset": 2_000_000.5, "used": 86],
            "codex|codex.secondary|exhausted": ["reset": 3_000_000, "used": 100],
        ])
        XCTAssertEqual(LimitNotificationSetting.readRecords(defaults), records)
    }

    func testEachMalformedEntryDropsOnlyItself() throws {
        let good = ["reset": 2_000_000.0, "used": 90.0]
        defaults.set([
            "claude|claude.five-hour|low": good,
            "claude|claude.five-hour": good,
            "claude|Claude.five-hour|low": good,
            "claude|claude.five-hour|amber": good,
            "codex|codex.primary|low": ["reset": 2_000_000.0],
            "codex|codex.secondary|low": ["reset": 2_000_000.0, "used": true],
            "antigravity|antigravity.gemini-5h|low": ["reset": Double.infinity, "used": 90.0],
            "antigravity|antigravity.3p-5h|low": "not a dictionary",
            "antigravity|antigravity.3p-weekly|exhausted": ["reset": 2_000_000.0, "used": -1.0],
            "antigravity|antigravity.gemini-weekly|exhausted": ["reset": 2_000_000.0, "used": 500.0],
        ], forKey: LimitNotificationSetting.recordsKey)

        XCTAssertEqual(LimitNotificationSetting.readRecords(defaults), [
            try key(.claude, "claude.five-hour", .low): LimitNotificationRecord(reset: Date(timeIntervalSince1970: 2_000_000), used: 90),
        ])
    }

    func testNotADictionaryReadsAsNoRecords() {
        defaults.set(["claude|claude.five-hour|low"], forKey: LimitNotificationSetting.recordsKey)
        XCTAssertEqual(LimitNotificationSetting.readRecords(defaults), [:])
    }
}
