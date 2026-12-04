import XCTest
import Foundation
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class ProviderSelectionTests: XCTestCase {
    private let registered: [ProviderID] = [.claude, .codex, .antigravity]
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

    private func normalized(_ order: [String]?, _ off: [String]?) -> ProviderSelection {
        ProviderSelection.normalized(storedOrder: order, storedOff: off, registered: registered)
    }

    // MARK: - normalized(storedOrder:storedOff:registered:), one test per plan row

    func testAbsentSettingsGiveDefaultAllOn() {
        let s = normalized(nil, nil)
        XCTAssertEqual(s.order, registered)
        XCTAssertEqual(s.off, [])
        XCTAssertEqual(s.active, registered)
    }

    func testStoredOrderKept() {
        let s = normalized(["antigravity", "claude", "codex"], nil)
        XCTAssertEqual(s.order, [.antigravity, .claude, .codex])
        XCTAssertEqual(s.off, [])
    }

    func testUnknownIdDropped() {
        let s = normalized(["grok", "codex", "claude", "antigravity"], nil)
        XCTAssertEqual(s.order, [.codex, .claude, .antigravity])
        XCTAssertEqual(s.off, [])
    }

    func testDuplicateKeepsFirst() {
        let s = normalized(["codex", "codex", "claude"], nil)
        XCTAssertEqual(s.order, [.codex, .claude, .antigravity])
        XCTAssertEqual(s.off, [])
    }

    func testMissingAppendedInDefaultOrder() {
        let s = normalized(["antigravity"], nil)
        XCTAssertEqual(s.order, [.antigravity, .claude, .codex])
        XCTAssertEqual(s.off, [])
    }

    func testEmptyOrderGivesDefault() {
        let s = normalized([], nil)
        XCTAssertEqual(s.order, registered)
        XCTAssertEqual(s.off, [])
    }

    func testOffUnknownIgnored() {
        let s = normalized(nil, ["grok", "codex"])
        XCTAssertEqual(s.order, registered)
        XCTAssertEqual(s.off, [.codex])
    }

    func testOffDuplicatesCollapse() {
        let s = normalized(nil, ["codex", "codex"])
        XCTAssertEqual(s.order, registered)
        XCTAssertEqual(s.off, [.codex])
    }

    func testAllOff() {
        let s = normalized(nil, ["claude", "codex", "antigravity"])
        XCTAssertEqual(s.order, registered)
        XCTAssertEqual(s.off, [.claude, .codex, .antigravity])
        XCTAssertEqual(s.active, [])
    }

    // MARK: - Transitions

    func testMovingMatchesArrayMove() {
        let s = normalized(nil, nil).moving(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        XCTAssertEqual(s.order, [.antigravity, .claude, .codex])
    }

    /// The order a drag gives must match what SwiftUI's `onMove` reports, including a
    /// downward move, where `toOffset` counts the gap before the moved row is removed.
    func testMovingDownwardUsesPreRemovalOffset() {
        let s = normalized(nil, nil).moving(fromOffsets: IndexSet(integer: 0), toOffset: 2)
        XCTAssertEqual(s.order, [.codex, .claude, .antigravity])
        let end = normalized(nil, nil).moving(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        XCTAssertEqual(end.order, [.codex, .antigravity, .claude])
    }

    func testMovingKeepsOffSet() {
        let s = normalized(nil, ["codex"]).moving(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        XCTAssertEqual(s.order, [.codex, .claude, .antigravity])
        XCTAssertEqual(s.off, [.codex])
        XCTAssertEqual(s.active, [.claude, .antigravity])
    }

    func testSettingOffKeepsPosition() {
        let s = normalized(nil, nil).setting(.codex, on: false)
        XCTAssertEqual(s.order, registered)
        XCTAssertEqual(s.off, [.codex])
        XCTAssertEqual(s.active, [.claude, .antigravity])
        XCTAssertEqual(s.setting(.codex, on: true), normalized(nil, nil))
    }

    /// The off set holds registered providers only, so a stray id cannot reach the coordinator.
    func testSettingUnregisteredProviderChangesNothing() throws {
        let grok = try ProviderID(validating: "grok")
        XCTAssertEqual(normalized(nil, nil).setting(grok, on: false), normalized(nil, nil))
    }

    // MARK: - ProviderSelectionSetting

    func testSettingReadsMalformedValueAsAbsent() {
        defaults.set(1, forKey: ProviderSelectionSetting.orderKey)
        defaults.set(1, forKey: ProviderSelectionSetting.offKey)
        defaults.set(1, forKey: ProviderSelectionSetting.onSinceKey)
        defaults.set(1, forKey: ProviderSelectionSetting.onPendingKey)

        XCTAssertEqual(ProviderSelectionSetting.read(defaults, registered: registered), normalized(nil, nil))
        XCTAssertEqual(ProviderSelectionSetting.readOnSince(defaults, registered: registered), [:])
        XCTAssertEqual(ProviderSelectionSetting.readOnPending(defaults, registered: registered), [])
    }

    func testOnSinceDropsUnknownIds() {
        defaults.set(["grok": 1, "codex": 2], forKey: ProviderSelectionSetting.onSinceKey)
        XCTAssertEqual(ProviderSelectionSetting.readOnSince(defaults, registered: registered),
                       [.codex: Date(timeIntervalSince1970: 2)])
    }

    func testResolveLaunchCutoffsConvertsPending() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let t5 = Date(timeIntervalSince1970: 5_000)
        ProviderSelectionSetting.writeOnPending([.codex], to: defaults)
        ProviderSelectionSetting.writeOnSince([.claude: t0], to: defaults)

        let cutoffs = ProviderSelectionSetting.resolveLaunchCutoffs(defaults, registered: registered, now: t5)

        XCTAssertEqual(cutoffs, [.claude: t0, .codex: t5])
        XCTAssertEqual(ProviderSelectionSetting.readOnPending(defaults, registered: registered), [])
        XCTAssertEqual(ProviderSelectionSetting.readOnSince(defaults, registered: registered), cutoffs)
    }

    func testWriteThenReadRoundTrips() {
        let selection = normalized(["antigravity", "claude", "codex"], ["claude"])
        let onSince: [ProviderID: Date] = [.codex: Date(timeIntervalSince1970: 1_234.5)]

        ProviderSelectionSetting.write(selection, to: defaults)
        ProviderSelectionSetting.writeOnSince(onSince, to: defaults)
        ProviderSelectionSetting.writeOnPending([.antigravity], to: defaults)

        XCTAssertEqual(ProviderSelectionSetting.read(defaults, registered: registered), selection)
        XCTAssertEqual(ProviderSelectionSetting.readOnSince(defaults, registered: registered), onSince)
        XCTAssertEqual(ProviderSelectionSetting.readOnPending(defaults, registered: registered), [.antigravity])
    }
}
