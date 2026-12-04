import XCTest
import Combine
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

/// Card row switches, Tasks 2 and 3 (plan `docs/superpowers/plans/2026-11-12-card-row-switches.md` v1.2). Every
/// card here comes from `popoverProviders()`, never the view model's initializer, so the filter is on the path
/// (Codex CR-1).
@MainActor
final class CardRowSwitchTests: XCTestCase {
    private var scratch: ScratchDefaults!
    private let now = Date(timeIntervalSince1970: 1_786_000_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        scratch = try ScratchDefaults()
    }

    override func tearDown() {
        scratch?.remove()
        super.tearDown()
    }

    private func makeItem() throws -> CoordinatorStatusItem {
        let readers = [
            ScriptedReader(descriptor: try FakeReader.claudeDescriptor(), calls: []),
            ScriptedReader(descriptor: try FakeReader.codexDescriptor(), calls: []),
            ScriptedReader(descriptor: try FakeReader.antigravityDescriptor(), calls: []),
        ]
        let registry = try ProviderRegistry(readers: readers, pinned: [.claude, .codex, .antigravity])
        let clock = TestWallClock(now)
        let coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: RecordingProviderSnapshotStore(),
            sampleLog: InMemoryUsageSampleLog(),
            wallClock: clock,
            sleeper: TestSleeper(),
            diagnostics: RecordingDiagnostics()
        )
        let item = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            notificationCenter: NotificationCenter(),
            userDefaults: scratch.defaults,
            createStatusItem: false,
            startTimer: false,
            startObservation: false,
            providerSwitched: { _, _ in }
        )
        item.updateUI(states: [
            .claude: ProviderState(lastGood: try snapshot(.claude, reading: { windows in
                ProviderReading(
                    windows: windows, pools: [],
                    freeResets: .available(expiries: [self.now.addingTimeInterval(86_400)]),
                    cloudCredit: .granted(limitDollars: 300, remainingDollars: 120, expiresAt: self.now.addingTimeInterval(864_000), locked: false),
                    purchasedCredit: .balance(minorUnits: 5492, exponent: 2, currency: "AUD")
                )
            }), status: .live),
            .codex: ProviderState(lastGood: try snapshot(.codex, reading: { windows in
                ProviderReading(
                    windows: windows, pools: [],
                    credits: .balance("515"),
                    freeResets: .available(expiries: [self.now.addingTimeInterval(172_800)])
                )
            }), status: .live)
        ])
        return item
    }

    private func snapshot(_ provider: ProviderID, reading: ([UsageWindow]) -> ProviderReading) throws -> ProviderSnapshot {
        let windows = [
            UsageWindow(
                id: try WindowID(validating: "\(provider.rawValue).five-hour"),
                pool: try QuotaPool(validating: "all"),
                period: .session,
                displayLabel: "5h",
                used: try Percentage(used: 40),
                resetsAt: now.addingTimeInterval(3_600)
            ),
        ]
        return ProviderSnapshot(
            provider: provider,
            reading: reading(windows),
            source: try SourceID(validating: "\(provider.rawValue).fake"),
            sourceDisplayName: "Fake",
            readAt: now
        )
    }

    private func cardLabels(_ item: CoordinatorStatusItem, _ provider: ProviderID) -> [String] {
        item.popoverProviders().first { $0.provider == provider }?.accountRows.map(\.label) ?? []
    }

    private func settingsValue(_ item: CoordinatorStatusItem, _ provider: ProviderID, _ row: CardRow) -> String? {
        let connection = item.settingsConnection(for: provider, now: now)
        switch row {
        case .freeResets: return connection.freeResetsText
        case .cloudCredit: return connection.cloudCreditText
        case .purchasedCredit: return connection.purchasedCreditText
        case .credits: return connection.creditsText
        }
    }

    func testFixtureShowsEveryRow() throws {
        let item = try makeItem()
        XCTAssertEqual(cardLabels(item, .claude), ["Free resets", "Cloud credit", "Usage credits"])
        XCTAssertEqual(cardLabels(item, .codex), ["Free resets", "Credits"])
    }

    /// One case per provider and row (Codex CR-1): the row leaves the card, nothing else moves, Settings keeps it.
    func testEachRowLeavesTheCardAndOnlyThatRow() throws {
        for provider in [ProviderID.claude, .codex] {
            for row in CardRow.rows(for: provider) {
                let item = try makeItem()
                let before = [ProviderID.claude, .codex].map { cardLabels(item, $0) }
                XCTAssertTrue(cardLabels(item, provider).contains(row.label), "\(provider).\(row) on the card before")

                item.setCardRow(row, for: provider, shown: false)

                XCTAssertFalse(cardLabels(item, provider).contains(row.label), "\(provider).\(row) gone from the card")
                for (index, other) in [ProviderID.claude, .codex].enumerated() {
                    let expected = before[index].filter { other != provider || $0 != row.label }
                    XCTAssertEqual(cardLabels(item, other), expected, "\(provider).\(row): \(other)'s other rows unchanged")
                }
                XCTAssertNotNil(settingsValue(item, provider, row), "\(provider).\(row) still in Settings")
                scratch.defaults.removeObject(forKey: CardRowSetting.key)
            }
        }
    }

    /// Both providers have free resets; hiding Codex's leaves Claude's (Codex CR-1).
    func testHidingIsScopedToTheProvider() throws {
        let item = try makeItem()
        item.setCardRow(.freeResets, for: .codex, shown: false)
        XCTAssertFalse(cardLabels(item, .codex).contains("Free resets"))
        XCTAssertTrue(cardLabels(item, .claude).contains("Free resets"))
    }

    /// An open popover hears the change at once (Codex CR-2): timers and observation are off, so only the setter
    /// can publish here.
    func testSetterPublishesBeforeItReturns() throws {
        let item = try makeItem()
        var notifications = 0
        let subscription = item.objectWillChange.sink { notifications += 1 }
        defer { subscription.cancel() }

        item.setCardRow(.cloudCredit, for: .claude, shown: false)

        XCTAssertGreaterThan(notifications, 0)
        XCTAssertFalse(cardLabels(item, .claude).contains("Cloud credit"))
    }

    func testHiddenRowSurvivesARestart() throws {
        let first = try makeItem()
        first.setCardRow(.purchasedCredit, for: .claude, shown: false)

        let second = try makeItem()
        XCTAssertEqual(cardLabels(second, .claude), ["Free resets", "Cloud credit"])
    }

    func testShownAgain() throws {
        let item = try makeItem()
        item.setCardRow(.cloudCredit, for: .claude, shown: false)
        item.setCardRow(.credits, for: .codex, shown: false)
        XCTAssertFalse(cardLabels(item, .claude).contains("Cloud credit"))
        XCTAssertEqual(scratch.defaults.array(forKey: CardRowSetting.key) as? [String], ["claude.cloudCredit", "codex.credits"])

        item.setCardRow(.cloudCredit, for: .claude, shown: true)

        XCTAssertEqual(cardLabels(item, .claude), ["Free resets", "Cloud credit", "Usage credits"])
        XCTAssertEqual(scratch.defaults.array(forKey: CardRowSetting.key) as? [String], ["codex.credits"])
        // No empty Claude entry is left behind, so the published set equals what a restart reads back.
        XCTAssertEqual(item.hiddenCardRows, [.codex: [.credits]])
        XCTAssertEqual(cardLabels(item, .codex), ["Free resets"])
    }

    /// A row the provider does not own is not a switch, so setting it changes nothing.
    func testRowTheProviderDoesNotOwnIsIgnored() throws {
        let item = try makeItem()
        item.setCardRow(.cloudCredit, for: .codex, shown: false)
        XCTAssertEqual(item.hiddenCardRows, [:])
        XCTAssertNil(scratch.defaults.array(forKey: CardRowSetting.key))
    }
}
