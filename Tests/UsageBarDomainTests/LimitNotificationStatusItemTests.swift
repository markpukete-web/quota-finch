import AppKit
import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

/// A poster that records each call and holds each completion until the test releases it.
@MainActor
private final class FakeLimitPoster: LimitNotificationPosting {
    struct Call {
        let identifier: String
        let title: String
        let body: String
        let done: @MainActor @Sendable ((any Error)?) -> Void
    }

    private(set) var calls: [Call] = []
    private(set) var requestCount = 0
    private(set) var settingsOpened = 0
    var settingsOpenSucceeds = true
    private var reads: [@MainActor @Sendable (LimitNotificationPermission) -> Void] = []
    private var requests: [@MainActor @Sendable (Result<Bool, any Error>) -> Void] = []

    var pendingReads: Int { reads.count }

    func requestPermission(_ done: @escaping @MainActor @Sendable (Result<Bool, any Error>) -> Void) {
        requestCount += 1
        requests.append(done)
    }

    func readPermission(_ done: @escaping @MainActor @Sendable (LimitNotificationPermission) -> Void) {
        reads.append(done)
    }

    func schedule(
        identifier: String,
        title: String,
        body: String,
        _ done: @escaping @MainActor @Sendable ((any Error)?) -> Void
    ) {
        calls.append(Call(identifier: identifier, title: title, body: body, done: done))
    }

    func openSettings() -> Bool {
        settingsOpened += 1
        return settingsOpenSucceeds
    }

    /// Answers every pending read, oldest first.
    func answerReads(_ permission: LimitNotificationPermission) {
        let pending = reads
        reads = []
        pending.forEach { $0(permission) }
    }

    /// Answers one pending read, by its place among the pending reads.
    func answerRead(at index: Int, _ permission: LimitNotificationPermission) {
        reads.remove(at: index)(permission)
    }

    func answerRequests(_ result: Result<Bool, any Error>) {
        let pending = requests
        requests = []
        pending.forEach { $0(result) }
    }
}

private final class RecordingRuntimeDiagnostics: RuntimeDiagnostics, @unchecked Sendable {
    private let lock = NSLock()
    private var _info: [String] = []
    var info: [String] { lock.withLock { _info } }
    func record(_ event: CoordinatorDiagnosticEvent) {}
    func logInfo(_ message: String) { lock.withLock { _info.append(message) } }
}

/// Plan `docs/superpowers/plans/2026-12-12-reset-notification.md`, "Tests, red first", tests 15 to 24. The rig is the
/// one in `MenuBarAttentionStatusItemTests`, with a scratch `UserDefaults`, a fake poster and recorded log lines.
@MainActor
final class LimitNotificationStatusItemTests: XCTestCase {
    private var clock: TestWallClock!
    private var scratch: ScratchDefaults!
    private var defaults: UserDefaults!
    private var diagnostics: RecordingRuntimeDiagnostics!
    private var registry: ProviderRegistry!
    private var coordinator: UsageCoordinator!
    private var items: [CoordinatorStatusItem] = []

    override func setUp() async throws {
        try await super.setUp()
        clock = TestWallClock(Date(timeIntervalSince1970: 1_786_000_000))
        scratch = try ScratchDefaults()
        defaults = scratch.defaults
        diagnostics = RecordingRuntimeDiagnostics()
    }

    override func tearDown() async throws {
        items = []
        scratch?.remove()
        scratch = nil
        defaults = nil
        try await super.tearDown()
    }

    // MARK: - Rig

    private func makeItem(
        poster: FakeLimitPoster?,
        providers: [ProviderID] = [.claude, .codex],
        userDefaults: UserDefaults? = nil
    ) throws -> CoordinatorStatusItem {
        let descriptors: [ProviderID: ReaderDescriptor] = [
            .claude: try FakeReader.claudeDescriptor(),
            .codex: try FakeReader.codexDescriptor(),
        ]
        let readers = providers.map { FakeReader(descriptor: descriptors[$0]!) }
        registry = try ProviderRegistry(readers: readers, pinned: providers)
        coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: clock,
            sleeper: TestSleeper(),
            diagnostics: RecordingDiagnostics(),
            automaticReadsAllowed: { true }
        )
        let item = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            sleeper: TestSleeper(),
            notificationCenter: NotificationCenter(),
            appNotificationCenter: NotificationCenter(),
            userDefaults: userDefaults ?? defaults,
            diagnostics: diagnostics,
            limitNotifications: poster,
            createStatusItem: true,
            statusBar: NSStatusBar(),
            startTimer: false,
            startObservation: false
        )
        item.limitNotificationTimeZone = { TimeZone(identifier: "UTC")! }
        items.append(item)
        return item
    }

    /// A poster whose launch read has answered allowed.
    private func allowedItem() throws -> (CoordinatorStatusItem, FakeLimitPoster) {
        let poster = FakeLimitPoster()
        let item = try makeItem(poster: poster)
        poster.answerReads(.allowed)
        return (item, poster)
    }

    private func window(
        _ provider: ProviderID,
        _ id: String,
        _ used: Double,
        period: QuotaPeriod = .session,
        resetsIn: TimeInterval = 3_600
    ) throws -> UsageWindow {
        UsageWindow(
            id: try WindowID(validating: id),
            pool: registry.descriptors[provider]!.presentation.corePool!,
            period: period,
            displayLabel: id,
            used: try Percentage(used: used),
            resetsAt: clock.now.addingTimeInterval(resetsIn)
        )
    }

    private func state(
        _ provider: ProviderID,
        _ windows: [UsageWindow],
        readAt: Date? = nil,
        status: ProviderStatus = .live
    ) throws -> ProviderState {
        let descriptor = registry.descriptors[provider]!
        let snapshot = ProviderSnapshot(
            provider: provider,
            reading: ProviderReading(windows: windows, pools: []),
            source: descriptor.source,
            sourceDisplayName: descriptor.sourceDisplayName,
            readAt: readAt ?? clock.now
        )
        return ProviderState(lastGood: snapshot, status: status)
    }

    private func claudeLow() throws -> [ProviderID: ProviderState] {
        [.claude: try state(.claude, [window(.claude, "claude.five-hour", 90)])]
    }

    /// The records as `UserDefaults` holds them, read directly and not through `LimitNotificationSetting`.
    private func savedRecords() -> [String: [String: Double]]? {
        defaults.dictionary(forKey: LimitNotificationSetting.recordsKey) as? [String: [String: Double]]
    }

    private var resetStamp: Int { Int(clock.now.timeIntervalSince1970) + 3_600 }

    // MARK: - Tests

    func test15_aReadThatMakesAWindowLowSchedulesOneNotification() throws {
        let (item, poster) = try allowedItem()
        item.updateUI(states: try claudeLow())

        XCTAssertEqual(poster.calls.count, 1)
        let call = try XCTUnwrap(poster.calls.first)
        XCTAssertEqual(call.title, "Claude 5-hour limit low")
        XCTAssertEqual(call.body, "10% left. Resets Thu 08:06.")
        XCTAssertTrue(call.identifier.hasPrefix("claude|claude.five-hour|low|"), call.identifier)
        XCTAssertNotNil(UUID(uuidString: String(call.identifier.dropFirst("claude|claude.five-hour|low|".count))))

        call.done(nil)
        XCTAssertEqual(diagnostics.info.filter { $0.hasPrefix("[NOTIFY] scheduled") }, [
            "[NOTIFY] scheduled window=claude|claude.five-hour band=low reset=2026-08-06T08:06:40Z",
        ])
    }

    func test16_relaunchInsideTheCycleStaysQuiet() throws {
        let (first, firstPoster) = try allowedItem()
        first.updateUI(states: try claudeLow())
        XCTAssertEqual(firstPoster.calls.count, 1)
        XCTAssertEqual(savedRecords(), [
            "claude|claude.five-hour|low": ["reset": Double(resetStamp), "used": 90],
        ])

        let (second, secondPoster) = try allowedItem()
        second.updateUI(states: try claudeLow())
        XCTAssertEqual(secondPoster.calls.count, 0, "a new status item on the same defaults must find the record")
    }

    func test17_recordIsSavedBeforeTheScheduleCompletes() throws {
        let (item, poster) = try allowedItem()
        item.updateUI(states: try claudeLow())
        XCTAssertNotNil(savedRecords()?["claude|claude.five-hour|low"], "saved while the schedule is still pending")
        item.updateUI(states: try claudeLow())
        XCTAssertEqual(poster.calls.count, 1)
        poster.calls[0].done(nil)
    }

    func test18_switchOffTellsAndRecordsNothing_switchOnTellsAtOnce() throws {
        let (item, poster) = try allowedItem()
        item.setLimitNotificationsEnabled(false)
        XCTAssertEqual(defaults.object(forKey: LimitNotificationSetting.enabledKey) as? Bool, false)
        item.updateUI(states: try claudeLow())
        XCTAssertEqual(poster.calls.count, 0)
        XCTAssertNil(savedRecords())

        item.setLimitNotificationsEnabled(true)
        XCTAssertEqual(poster.calls.count, 1, "turning the switch on decides at once, without another read")
        XCTAssertTrue(item.limitNotificationsEnabled)
    }

    func test19_onlyAllowedTells_andAnOlderPermissionReadIsIgnored() throws {
        let poster = FakeLimitPoster()
        let item = try makeItem(poster: poster)
        for permission in [LimitNotificationPermission.refused, .notAnswered, .unknown(9)] {
            poster.answerReads(permission)
            item.updateUI(states: try claudeLow())
            XCTAssertEqual(poster.calls.count, 0, "\(permission) must not tell")
            XCTAssertNil(savedRecords(), "\(permission) must not record")
        }

        poster.answerReads(.allowed)
        XCTAssertEqual(poster.calls.count, 1, "a change to allowed decides at once")
        XCTAssertEqual(diagnostics.info.filter { $0 == "[NOTIFY] permission allowed" }.count, 1)

        item.refreshLimitNotificationPermission()
        item.refreshLimitNotificationPermission()
        XCTAssertEqual(poster.pendingReads, 2)
        poster.answerRead(at: 1, .allowed)
        poster.answerRead(at: 0, .refused)
        XCTAssertEqual(item.limitNotificationPermission, .allowed, "the older read completed last and is ignored")
    }

    func test20a_aFailedReadDoesNotTell() throws {
        let (item, poster) = try allowedItem()
        item.updateUI(states: [
            .claude: try state(.claude, [window(.claude, "claude.five-hour", 90)], status: .failed("boom")),
        ])
        XCTAssertEqual(poster.calls.count, 0)
        XCTAssertNil(savedRecords())
    }

    func test20b_aStaleReadingWithItsResetAheadDoesNotTell() throws {
        let (item, poster) = try allowedItem()
        item.updateUI(states: [
            .claude: try state(
                .claude, [window(.claude, "claude.five-hour", 90, resetsIn: 7_200)],
                readAt: clock.now.addingTimeInterval(-(Eligibility.maxStaleness + 1))
            ),
        ])
        XCTAssertEqual(poster.calls.count, 0)
        XCTAssertNil(savedRecords())
    }

    /// `updateUI` masks a switched-off provider before anything counts it.
    func test20c_aSwitchedOffProviderDoesNotTell() throws {
        let (item, poster) = try allowedItem()
        item.setProvider(.codex, on: false)
        item.updateUI(states: [.codex: try state(.codex, [window(.codex, "codex.primary", 90)])])
        XCTAssertEqual(poster.calls.count, 0)
        XCTAssertNil(savedRecords())
    }

    /// With no poster nothing is recorded, even with an allowed permission and a flagged reading (Codex stage review
    /// S6): the permission alone must not be what keeps the records empty.
    func test21_noPosterTellsAndRecordsNothing() throws {
        let item = try makeItem(poster: nil)
        item.setLimitNotificationPermissionForProbe(.allowed)
        let before = item.attentionRefreshCount
        item.updateUI(states: try claudeLow())
        XCTAssertGreaterThan(item.attentionRefreshCount, before)
        XCTAssertNil(savedRecords())
    }

    func test22_aFailedScheduleIsLoggedAndTheRecordStays() throws {
        let (item, poster) = try allowedItem()
        item.updateUI(states: try claudeLow())
        // An interrupted connection to the notification service: an ordinary failure, not a refusal.
        poster.calls[0].done(NSError(domain: NSCocoaErrorDomain, code: NSXPCConnectionInterrupted))

        XCTAssertEqual(diagnostics.info.filter { $0.contains("scheduling failed") }, [
            "[NOTIFY] scheduling failed window=claude|claude.five-hour band=low error=NSCocoaErrorDomain 4097",
        ])
        XCTAssertNotNil(savedRecords()?["claude|claude.five-hour|low"])
        item.updateUI(states: try claudeLow())
        XCTAssertEqual(poster.calls.count, 1, "no retry inside the cycle (Mark's default 6)")
    }

    func test23_aFailedPermissionRequestIsLoggedAndReadsAsNotAnswered() throws {
        let poster = FakeLimitPoster()
        let item = try makeItem(poster: poster)
        poster.answerReads(.notAnswered)
        XCTAssertEqual(poster.requestCount, 1, "with the switch on and no answer, the launch asks")

        poster.answerRequests(.failure(NSError(domain: "UNErrorDomain", code: 7)))
        XCTAssertEqual(poster.pendingReads, 1, "the request's completion reads the permission again")
        poster.answerReads(.notAnswered)
        XCTAssertEqual(diagnostics.info.filter { $0.contains("request failed") }, [
            "[NOTIFY] permission request failed error=UNErrorDomain 7",
        ])
        XCTAssertEqual(item.limitNotificationPermission, .notAnswered)

        item.setLimitNotificationsEnabled(false)
        item.setLimitNotificationsEnabled(true)
        XCTAssertEqual(poster.requestCount, 1, "asked once per launch, even when the switch goes off and on")
    }

    /// Codex stage review S1: notifications were turned off after the last permission read. macOS refuses the request,
    /// so the record is released and the cycle can still tell once permission is back. Another window's record stays.
    func test25_aRefusalForNotAllowedReleasesOnlyThatRecord() throws {
        let (item, poster) = try allowedItem()
        item.updateUI(states: [
            .claude: try state(.claude, [window(.claude, "claude.five-hour", 90)]),
            .codex: try state(.codex, [window(.codex, "codex.primary", 90)]),
        ])
        XCTAssertEqual(poster.calls.count, 2)
        poster.calls[0].done(NSError(domain: "UNErrorDomain", code: 1))

        XCTAssertNil(savedRecords()?["claude|claude.five-hour|low"])
        XCTAssertNotNil(savedRecords()?["codex|codex.primary|low"])
        XCTAssertEqual(diagnostics.info.filter { $0.contains("not allowed") }, [
            "[NOTIFY] scheduling not allowed window=claude|claude.five-hour band=low error=UNErrorDomain 1 record released",
        ])
        XCTAssertGreaterThan(poster.pendingReads, 0, "the stale permission is read again")
        poster.answerReads(.refused)
        item.updateUI(states: try claudeLow())
        XCTAssertEqual(poster.calls.count, 2, "nothing while refused")

        poster.answerReads(.allowed)
        XCTAssertEqual(poster.calls.map(\.title).last, "Claude 5-hour limit low", "told once permission is back")
        XCTAssertEqual(poster.calls.count, 3)
    }

    /// The release checks the record is still the one that decision wrote. A refusal that arrives after the next cycle
    /// has told must not release the new cycle's record.
    func test26_aLateRefusalKeepsALaterCyclesRecord() throws {
        let (item, poster) = try allowedItem()
        item.updateUI(states: try claudeLow())
        clock.advance(by: 3_600 + LimitNotificationRule.grace + 60)
        item.updateUI(states: try claudeLow())
        XCTAssertEqual(poster.calls.count, 2, "the next cycle tells")

        poster.calls[0].done(NSError(domain: "UNErrorDomain", code: 1))
        XCTAssertNotNil(savedRecords()?["claude|claude.five-hour|low"])
        XCTAssertEqual(diagnostics.info.filter { $0.contains("not allowed") }, [
            "[NOTIFY] scheduling not allowed window=claude|claude.five-hour band=low error=UNErrorDomain 1 record not released, a later decision changed or ended it",
        ])
    }

    /// Codex PR #35 review: a 5-hour window that jumps to 100% is recorded as Exhausted and as Low. A refusal releases
    /// both, so a reading back at 99% tells Low once permission returns.
    func test28_aRefusedJumpToExhaustedReleasesTheLowRecordItWrote() throws {
        let (item, poster) = try allowedItem()
        item.updateUI(states: [.claude: try state(.claude, [window(.claude, "claude.five-hour", 100)])])
        XCTAssertEqual(poster.calls.map(\.title), ["Claude 5-hour limit used up"])
        XCTAssertNotNil(savedRecords()?["claude|claude.five-hour|low"])

        poster.calls[0].done(NSError(domain: "UNErrorDomain", code: 1))
        XCTAssertNil(savedRecords()?["claude|claude.five-hour|exhausted"])
        XCTAssertNil(savedRecords()?["claude|claude.five-hour|low"], "nothing was shown, so Low goes too")

        poster.answerReads(.refused)
        item.updateUI(states: [.claude: try state(.claude, [window(.claude, "claude.five-hour", 99)])])
        XCTAssertEqual(poster.calls.count, 1, "nothing while refused")
        poster.answerReads(.allowed)
        XCTAssertEqual(poster.calls.map(\.title).last, "Claude 5-hour limit low", "told once permission is back")
        XCTAssertEqual(poster.calls.count, 2)
    }

    /// The release keeps a Low record from a notification that was shown before the refused Exhausted one.
    func test29_aRefusedExhaustedKeepsALowRecordAlreadyShown() throws {
        let (item, poster) = try allowedItem()
        item.updateUI(states: try claudeLow())
        poster.calls[0].done(nil)
        let low = savedRecords()?["claude|claude.five-hour|low"]
        XCTAssertNotNil(low)

        item.updateUI(states: [.claude: try state(.claude, [window(.claude, "claude.five-hour", 100)])])
        XCTAssertEqual(poster.calls.map(\.title).last, "Claude 5-hour limit used up")
        poster.calls[1].done(NSError(domain: "UNErrorDomain", code: 1))
        XCTAssertNil(savedRecords()?["claude|claude.five-hour|exhausted"])
        XCTAssertEqual(savedRecords()?["claude|claude.five-hour|low"], low, "Low was shown, so it stays")

        poster.answerReads(.refused)
        item.updateUI(states: [.claude: try state(.claude, [window(.claude, "claude.five-hour", 99)])])
        poster.answerReads(.allowed)
        XCTAssertEqual(poster.calls.count, 2, "Low is not told twice")
    }

    /// Mark, 12 Dec 2026: a weekly limit at Low notifies, and the badge does not change (it marks Low on 5-hour
    /// windows only).
    func test30_aWeeklyLimitAtLowNotifiesAndTheBadgeStaysPlain() throws {
        let (item, poster) = try allowedItem()
        item.updateUI(states: [.claude: try state(.claude, [
            window(.claude, "claude.five-hour", 6),
            window(.claude, "claude.seven-day", 90, period: .weekly, resetsIn: 86_400),
        ])])
        XCTAssertEqual(poster.calls.map(\.title), ["Claude weekly limit low"])
        XCTAssertEqual(poster.calls.first?.body.hasPrefix("10% left. Resets "), true, poster.calls.first?.body ?? "")
        XCTAssertEqual(item.attention, .plain)
    }

    func test27_openNotificationSettingsLogsOnlyAFailedOpen() throws {
        let (item, poster) = try allowedItem()
        let logged = { self.diagnostics.info.filter { $0.contains("Notification Settings") } }
        item.openNotificationSettings()
        XCTAssertEqual(logged(), [], "an open that worked logs nothing")
        poster.settingsOpenSucceeds = false
        item.openNotificationSettings()
        XCTAssertEqual(poster.settingsOpened, 2)
        // Checked after each call: an inverted guard also logs exactly one line in total (worker's mutation 26).
        XCTAssertEqual(logged(), ["[NOTIFY] could not open Notification Settings"])
    }

    /// Codex re-check R4: the coordinator's own loop must schedule both bands of one refresh, not the badge's top one.
    func test24_oneRefreshWithLowAndExhaustedSchedulesBothInOrder() throws {
        let (item, poster) = try allowedItem()
        item.updateUI(states: [.claude: try state(.claude, [
            window(.claude, "claude.seven-day", 100, period: .weekly, resetsIn: 86_400),
            window(.claude, "claude.five-hour", 90),
        ])])
        XCTAssertEqual(poster.calls.map(\.title), ["Claude 5-hour limit low", "Claude weekly limit used up"])
    }
}
