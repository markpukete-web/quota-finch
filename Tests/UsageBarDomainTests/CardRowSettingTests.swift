import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

/// Card row switches, Task 1 (plan `docs/superpowers/plans/2026-11-12-card-row-switches.md` v1.2): which rows each
/// provider owns, and how the hidden set is stored.
final class CardRowSettingTests: XCTestCase {
    private var scratch: ScratchDefaults!
    private let registered: [ProviderID] = [.claude, .codex, .antigravity]

    override func setUpWithError() throws {
        try super.setUpWithError()
        scratch = try ScratchDefaults()
    }

    override func tearDown() {
        scratch?.remove()
        super.tearDown()
    }

    func testRowsForProvider() {
        XCTAssertEqual(CardRow.rows(for: .claude), [.freeResets, .cloudCredit, .purchasedCredit])
        XCTAssertEqual(CardRow.rows(for: .codex), [.freeResets, .credits])
        XCTAssertEqual(CardRow.rows(for: .antigravity), [])
        XCTAssertEqual(CardRow.rows(for: try! ProviderID(validating: "gemini")), [])
    }

    func testRoundTrip() {
        let hidden: [ProviderID: Set<CardRow>] = [.claude: [.cloudCredit, .freeResets], .codex: [.credits]]
        CardRowSetting.write(hidden, to: scratch.defaults)
        XCTAssertEqual(scratch.defaults.array(forKey: CardRowSetting.key) as? [String],
                       ["claude.cloudCredit", "claude.freeResets", "codex.credits"])
        XCTAssertEqual(CardRowSetting.read(scratch.defaults, registered: registered), hidden)
    }

    func testEmptySetsAreNotStored() {
        CardRowSetting.write([.claude: [], .codex: [.credits]], to: scratch.defaults)
        XCTAssertEqual(scratch.defaults.array(forKey: CardRowSetting.key) as? [String], ["codex.credits"])
        XCTAssertEqual(CardRowSetting.read(scratch.defaults, registered: registered), [.codex: [.credits]])
    }

    func testLenientRead() {
        XCTAssertEqual(CardRowSetting.read(scratch.defaults, registered: registered), [:], "missing key")

        scratch.defaults.set("claude.cloudCredit", forKey: CardRowSetting.key)
        XCTAssertEqual(CardRowSetting.read(scratch.defaults, registered: registered), [:], "not an array")

        let junk: [Any] = ["gemini.credits", "claude.bogus", "codex.cloudCredit", "claude", "claude.cloudCredit.x",
                           "Claude.cloudCredit", "", 7]
        for bad in junk {
            scratch.defaults.set([bad, "codex.credits"], forKey: CardRowSetting.key)
            XCTAssertEqual(CardRowSetting.read(scratch.defaults, registered: registered), [.codex: [.credits]],
                           "\(bad) must be ignored and its valid neighbour kept")
        }

        scratch.defaults.set(["claude.freeResets", "claude.freeResets"], forKey: CardRowSetting.key)
        XCTAssertEqual(CardRowSetting.read(scratch.defaults, registered: registered), [.claude: [.freeResets]])

        // A provider that is valid but not registered in this build reads as absent.
        scratch.defaults.set(["antigravity.credits", "codex.credits"], forKey: CardRowSetting.key)
        XCTAssertEqual(CardRowSetting.read(scratch.defaults, registered: [.codex]), [.codex: [.credits]])
        scratch.defaults.set(["claude.cloudCredit"], forKey: CardRowSetting.key)
        XCTAssertEqual(CardRowSetting.read(scratch.defaults, registered: [.codex]), [:])
    }
}
