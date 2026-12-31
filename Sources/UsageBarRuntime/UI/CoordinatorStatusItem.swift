import AppKit
import Foundation
import Network
import SwiftUI
import UsageBarDomain
import UsageBarProviders

@MainActor
public final class CoordinatorStatusItem: ObservableObject {
    public let coordinator: UsageCoordinator
    public let registry: ProviderRegistry
    public let clock: any WallClock
    public let sleeper: any Sleeper
    public let userDefaults: UserDefaults?

    /// What this process actually built. Always present: Claude is pinned, so its descriptor exists.
    public var loadedClaudeSource: ClaudeSource? {
        registry.descriptors[.claude].flatMap { ClaudeSource(rawValue: $0.source.rawValue) }
    }

    /// What the key says; `.cli` when defaults are present and the key is absent, which is the same
    /// read `live()` made so it matches what loaded; what loaded when there are no defaults (probes).
    @Published public private(set) var savedClaudeSource: ClaudeSource

    public var claudeSourceAppliesNextLaunch: Bool {
        savedClaudeSource != loadedClaudeSource
    }

    /// Writes the preference and nothing else: no refresh, no coordinator call, no state change.
    /// Selecting the already saved source is a no-op and does not write.
    public func selectClaudeSource(_ source: ClaudeSource) {
        guard source != savedClaudeSource else { return }
        if let userDefaults { ClaudeSourceSetting.write(source, to: userDefaults) }
        savedClaudeSource = source
    }

    /// The line under the picker. Lives here, not in the view, so a test can assert both spellings.
    public func claudeSourceStatusText() -> String {
        let active = loadedClaudeSource?.displayName ?? "Claude"
        if claudeSourceAppliesNextLaunch {
            return "Active: \(active) · \(savedClaudeSource.displayName) applies next launch"
        }
        return "Active: \(active)"
    }

    private let claudeDesktopSetup: (any ClaudeDesktopSetupRunning)?
    @Published public private(set) var isClaudeDesktopSetupRunning = false
    /// One line under the setup item; nil until a run finishes, cleared when the next run starts.
    @Published public private(set) var claudeDesktopSetupResultText: String?

    /// Lets `RenderProbe` (same module) draw the setup result row without running a setup.
    /// Internal, not public: production sets this line only from `runClaudeDesktopSetup`, and a
    /// public mutator would invite callers outside the probe to fake a result.
    internal func setClaudeDesktopSetupResultTextForProbe(_ text: String?) {
        claudeDesktopSetupResultText = text
    }

    public static let readFailedTitle = "Read failed"
    public static let signInRequiredTitle = "Sign in required"
    public static let rateLimitedTitle = "Rate limited"
    public static let couldNotStartTitle = "Could not start"

    /// The one "HH:mm" formatter for every clock time the Settings panes show: last answer, next
    /// check, earlier problem and the rate-limit deadline. One instance so the four cannot drift
    /// apart, and because a `DateFormatter` is costly to build on each call. It holds no zone: the
    /// caller's zone is set per call, the way the popover's reset formatters take theirs, so a Mac
    /// that changes zone while Quota Finch runs shows the new zone at the next render (a cached
    /// `.current` would keep the old one until relaunch), and a test can pin the zone.
    private static let shortTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    static func shortTime(_ date: Date, in timeZone: TimeZone) -> String {
        shortTimeFormatter.timeZone = timeZone
        return shortTimeFormatter.string(from: date)
    }

    private static let shortDayTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE HH:mm"
        return formatter
    }()

    /// "EEE HH:mm", en_US_POSIX, the zone set per call, beside `shortTime` (`:58-74`) and for the same reasons.
    static func shortDayTime(_ date: Date, in timeZone: TimeZone) -> String {
        shortDayTimeFormatter.timeZone = timeZone
        return shortDayTimeFormatter.string(from: date)
    }

    /// False while Claude is off: setup asks for keychain access, and off promises no account work (v1.3 design,
    /// "Anti-goals", 4 Nov 2026). A setup already running when Claude turns off finishes, and the coordinator refuses
    /// its follow-up refresh.
    public var canRunClaudeDesktopSetup: Bool {
        claudeDesktopSetup != nil && !isClaudeDesktopSetupRunning && !providerSelection.off.contains(.claude)
    }

    public func runClaudeDesktopSetup() async {
        guard let setup = claudeDesktopSetup, !isClaudeDesktopSetupRunning, !providerSelection.off.contains(.claude) else { return }
        isClaudeDesktopSetupRunning = true
        claudeDesktopSetupResultText = nil
        defer { isClaudeDesktopSetupRunning = false }
        do {
            let outcome = try await setup.authorize()
            claudeDesktopSetupResultText = Self.claudeDesktopSetupResultText(outcome, desktopLoaded: loadedClaudeSource == .desktop)
            if outcome == .accessible, loadedClaudeSource == .desktop {
                await performUserRefresh()   // admitted user refresh (Scheduling.swift:30–77); if admitted, spawns a fresh helper in silent mode as the only proof the grant persisted
            }
        } catch let failure as ReadFailure {
            claudeDesktopSetupResultText = Self.claudeDesktopSetupFailureText(failure)
        } catch {
            claudeDesktopSetupResultText = "Setup failed before the helper ran"
        }
    }

    /// One line per outcome; no two outcomes share a line (Codex C3).
    public static func claudeDesktopSetupResultText(_ outcome: ClaudeDesktopSetupOutcome, desktopLoaded: Bool) -> String {
        switch outcome {
        case .accessible:
            return desktopLoaded
                ? "Access check passed. If you chose Allow rather than Always Allow, silent reads will fail; run setup again and choose Always Allow."
                : "Access check passed. If you chose Allow rather than Always Allow, run setup again once Claude Desktop is active."
        case .permissionRequired: return "Access was not granted"
        case .declined: return "Access was denied in the dialog"
        case .missing: return "No Claude Desktop credential found. Open Claude Desktop and sign in."
        case .invalidData: return "Claude Desktop credential could not be read"
        case .helperTimedOut: return "The dialog was not answered within 3 minutes"
        case .interactionControlFailed: return "Keychain interaction could not be enabled"
        case .interactionRestoreFailed: return "Keychain interaction could not be restored"
        case .other: return "Keychain returned an unexpected status"
        case .protocolFailure: return "Helper answered outside its protocol"
        }
    }

    /// Failures before or around the helper run.
    public static func claudeDesktopSetupFailureText(_ failure: ReadFailure) -> String {
        switch failure {
        case .unavailable(.providerBinaryMissing):
            return "Claude Desktop helper is missing from this build"
        case .unavailable(.providerSpawnFailed(let token)):
            return "Could not start the Claude Desktop helper (\(token))"
        case .transport(let token) where token.hasPrefix("claude_desktop_helper_runner_timed_out_"):
            return "Helper ran out of time before the dialog was answered (\(token))"
        case .transport(let token), .invalidPayload(let token):
            return "Helper did not finish cleanly (\(token))"
        default:
            return "Setup failed before the helper ran"
        }
    }

    public static let appearanceSettingsKey = "settings.appearance"

    @Published public private(set) var currentStates: [ProviderID: ProviderState] = [:]
    @Published public private(set) var currentSlots: [MenuBarSlot] = []
    @Published public private(set) var currentHeadline: MenuBarHeadline?
    @Published public private(set) var currentTitle: String = ""
    @Published public private(set) var currentAccessibility: String = "Quota Finch — open usage"
    @Published public private(set) var currentEligibleWindows: [ProviderID: [UsageWindow]] = [:]
    @Published public private(set) var currentBarImage: NSImage?
    @Published public private(set) var savedAppearance: AppearancePreference = .system
    @Published public private(set) var expandedPools: [ProviderID: Set<QuotaPool>] = [:]
    @Published public private(set) var expandedResetTimes: Set<ProviderID> = []
    @Published public private(set) var loginItemStatus: LoginItemStatus?
    @Published public private(set) var loginItemError: String?

    private let loginItem: LoginItemControl?
    private let diagnostics: (any RuntimeDiagnostics)?

    /// The reset notification (plan `docs/superpowers/plans/2026-12-12-reset-notification.md`). Nil, the default, tells
    /// nothing, so tests and the render probe stay silent. The status item holds the poster for the app's life, because
    /// the notification centre holds its delegate weakly.
    private let limitNotifications: (any LimitNotificationPosting)?
    /// The Settings switch. Absent in `UserDefaults` means on (Mark's default 3, 12 Dec 2026).
    @Published public private(set) var limitNotificationsEnabled: Bool
    /// What macOS last said, or nil before the first answer.
    @Published public private(set) var limitNotificationPermission: LimitNotificationPermission?
    /// Permission reads are numbered so a slow read cannot overwrite a newer answer (Codex plan review A4).
    private var permissionReadsStarted = 0
    private var permissionReadApplied = 0
    private var hasRequestedLimitPermission = false
    /// The zone of the reset time in a notification's text, read at each tell. Tests pin it.
    var limitNotificationTimeZone: () -> TimeZone = { .current }

    /// The full provider order and the off set, as Settings last left them. The checkbox and the popover read
    /// this, so a click shows at once, before the coordinator has applied it (v1.3 Settings, 4 Nov 2026).
    @Published public private(set) var providerSelection: ProviderSelection
    /// The account rows Mark switched off the card, per provider. Published so an open popover redraws at the click
    /// (Codex CR-2, plan 2026-11-12-card-row-switches.md). Settings' own rows ignore it.
    @Published public private(set) var hiddenCardRows: [ProviderID: Set<CardRow>]
    /// When the coordinator committed each provider's last On. A reading taken at or before it is from before
    /// the off stretch, so `updateUI` masks it.
    private var onSince: [ProviderID: Date]
    /// Clicks per provider whose chain step has not finished. While above zero, `updateUI` masks the provider:
    /// a read can complete after the click and before the coordinator commits, with a `readAt` later than any
    /// time taken at the click (Codex v3 plan recheck, R1).
    private var pendingSwitches: [ProviderID: Int] = [:]
    /// Tail of the serial chain that applies clicks to the coordinator in click order.
    private var switchChain: Task<Void, Never>?
    /// The read started by the latest On. Kept so tests can await it. Production never awaits it.
    private(set) var latestEnableRead: Task<Void, Never>?
    /// When each denied enable read may retry: the combined floor (Retry-After, minimum interval, backoff) of the
    /// coordinator's state in the denial, fixed at that moment. The timer aims at it, and at once if it is overdue, so
    /// a tick that comes earlier for another gate does not fall back to the five-minute cadence (Codex F5 on slice 1,
    /// 6 Nov 2026). A tick at or after the deadline retries that provider alone and keeps the retry only if a gate
    /// still refuses (`runDueEnableRetries`). Spending it on an observed `lastAttempt` went wrong when the clock moved
    /// back, when two attempts shared a timestamp, and when the view lagged the coordinator. Dropping it once its date
    /// passed lost it when the clock jumped (Codex R1 and its re-checks, 6 Nov 2026).
    /// ponytail: a read that serves the retry before its deadline leaves one extra tick at the deadline. The
    /// coordinator's gates still decide whether that tick reads. Track an admission identity if that ever costs.
    private var pendingEnableRetries: [ProviderID: Date] = [:]
    /// Polarity: **on**. Production suspends or resumes the Antigravity supervisor here.
    private let providerSwitched: (@Sendable (ProviderID, Bool) async -> Void)?
    private let switchLog: (any ProviderSwitchRecording)?
    /// Switch numbers reserved so far, per provider. Reserved and saved at the click, before the stored setting
    /// changes, so a quit or a failed append at any later point leaves a number with no record in the switch log
    /// (v1.3 slice 2 plan, "The record and its sequence number"; Codex re-review F1 B, 6 Nov 2026).
    private var switchSeq: [ProviderID: Int]
    /// The off set and switch numbers as of the last finished switch step. History reads these, not the click:
    /// `providerSelection` changes at the click and the record lands later, so a reload in between would flag every
    /// click as a lost record. They change with the append, in one main-actor step (slice 2 plan, Task 4).
    private var committedOff: Set<ProviderID>
    private var committedSeq: [ProviderID: Int]

    public func refreshLoginItemStatus() {
        loginItemStatus = loginItem?.status()
    }

    public func openLoginItemSettings() {
        loginItem?.openSystemSettings()
    }

    public func setOpenAtLogin(_ on: Bool) {
        guard let loginItem else { return }
        let currentStatus = loginItem.status()
        do {
            if on {
                switch currentStatus {
                case .notRegistered, .notFound:
                    try loginItem.register()
                case .enabled, .requiresApproval, .unknown:
                    break
                }
            } else {
                switch currentStatus {
                case .enabled, .requiresApproval:
                    try loginItem.unregister()
                case .notRegistered, .notFound, .unknown:
                    break
                }
            }
            loginItemError = nil
            userDefaults?.set(true, forKey: LoginItemFirstLaunch.offeredKey)
        } catch {
            let detail = LoginItemError.describe(error)
            let action = on ? "settings-on" : "settings-off"
            loginItemError = "Could not turn \(on ? "on" : "off") Open at login: \(detail)"
            diagnostics?.logInfo(LoginItemError.failureLine(action: action, detail: detail))
        }
        refreshLoginItemStatus()
    }

    public static let appearanceDidChangeNotification = Notification.Name("AppleInterfaceThemeChangedNotification")

    // Tests pass a private NSStatusBar() so their items stay out of Mark's menu bar: on 30 Sep 2026 such an item had a
    // button in a 0 pt tall window and the menu bar did not change, while a real NSPopover could not be shown from it
    // (scratch/finches-tests-2026-09-30/probe.log). A test that needs a popover on screen needs `.system`.
    let statusBar: NSStatusBar

    // Tests set this seam to present invisibly (alpha 0, ignores mouse, no activation) so suites do not flash
    // windows on Mark's screen or take focus (seen 2 Oct 2026, every suite flashed History and Settings windows on
    // Mark's screen and took focus).
    var presentWindow: @MainActor (NSWindowController) -> Void = { controller in
        NSApp?.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }
    var statusItem: NSStatusItem?
    var popover: NSPopover?
    private var quitHandler: @MainActor () -> Void
    var aboutWindowController: AboutWindowController?
    var settingsWindowController: SettingsWindowController?
    public var onAppearanceChanged: (@MainActor (NSAppearance?) -> Void)?
    private var observationTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var isTicking = false
    private var wakeObserver: WakeObserverBox?
    private var willSleepObserver: WakeObserverBox?
    private var appearanceObserver: WakeObserverBox?
    private var distributedAppearanceObserver: WakeObserverBox?
    private var popoverCloseObserver: WakeObserverBox?
    private var clockChangeObserver: WakeObserverBox?
    private var outsideMouseDownMonitor: MouseDownMonitorBox?
    private let mouseDownMonitor: any GlobalMouseDownMonitoring
    private var pathMonitor: NWPathMonitor?
    private let systemSleepState: SystemSleepState?
    private struct PendingRecovery {
        var generation: UInt64
        var budget: Int
        var transportRetries: Int
        var workTask: Task<Void, Never>?
        var timerTask: Task<Void, Never>?
    }

    // Growing gaps for transport retries during wake recovery (plan 2026-10-03-wake-retry-and-refresh-feedback.md).
    // On 3 Oct 2026, DNS name lookup lagged 69-158 s behind wake. The retry gaps [30, 60, 120]s place the last
    // retry at ~210 s to cover that lag, with a 30 s initial gap because Antigravity's own floor is 5 s.
    // Episode bounds: four owned reads for an all-transport episode, five when it mixes failure kinds, two for
    // non-transport only, without consuming the failure ramp.
    private static let transportRetryGaps: [TimeInterval] = [30, 60, 120]

    private var pendingRecoveries: [ProviderID: PendingRecovery] = [:]
    private var nextRecoveryGeneration: UInt64 = 0
    // Internal boundary hooks keep the denial/subscription and timer-dispatch race tests
    // deterministic; production leaves them nil. Capture by value, never retain the owner.
    var recoveryBeforeObserve: (@Sendable () async -> Void)?
    var recoveryDidObserve: (@Sendable () -> Void)?
    var recoveryBeforeTimerDispatch: (@Sendable () async -> Void)?
    var onDidUpdateUI: (@Sendable ([ProviderID: ProviderState]) -> Void)?
    // NWPathMonitor reports the current path as soon as it starts, so seeding this
    // true means an app launched while already online does not fire a spurious refresh.
    private var wasNetworkSatisfied = true
    private let notificationCenter: NotificationCenter
    /// `NSPopover.didCloseNotification` posts on `NotificationCenter.default`, not on the workspace
    /// centre that `notificationCenter` observes for wake and appearance. Tests inject their own.
    private let appNotificationCenter: NotificationCenter
    public private(set) var scheduledDelays: [TimeInterval] = []
    /// What the menu bar finch shows (`MenuBarAttention`). No view reads it, so it is not `@Published`.
    private(set) var attention: MenuBarAttention = .plain
    /// How many times `refreshAttention()` has run, and the task that waits for the icon's next change. Tests read
    /// both to see a deadline fire, and a replaced one not fire (plan 2026-12-12, tests 3.6 and 3.7).
    private(set) var attentionRefreshCount = 0
    private(set) var attentionDeadlineTask: Task<Void, Never>?
    private(set) var attentionBadgeView: NSImageView?
    /// The popover's choices, in the selector's order.
    public enum PopoverView: String, CaseIterable, Sendable {
        case quota, tokens, history

        public var title: String {
            switch self {
            case .quota: "Quota"
            case .tokens: "Tokens"
            case .history: "History"
            }
        }
    }

    @Published public private(set) var popoverView: PopoverView = .quota
    public let popoverHistory: HistoryLoader
    public let popoverTokens: TokensLoader
    public let windowHistory: HistoryLoader
    var historyWindowController: HistoryWindowController?
    @Published public private(set) var historyWindowProvider: ProviderID?
    /// The window shows the Days grids. Kept apart from `windowHistory.span`, which stays the one record of the span,
    /// and kept while the app runs so reopening from the popover returns to Days (usage heatmap plan, design call 11).
    @Published public private(set) var historyWindowShowsDays = false
    public var historyWindowChoice: HistoryWindowChoice {
        historyWindowShowsDays ? .days : .span(windowHistory.span)
    }
    private(set) var includesSessionLinesAtThirtyDaysForProbe = false
    private(set) var tokensHoverForProbe: TokensHover?

    public func selectPopoverView(_ view: PopoverView) {
        guard view != popoverView else { return }
        popoverView = view
        switch view {
        case .history:
            popoverTokens.deactivate()
            popoverHistory.activate()
        case .tokens:
            popoverHistory.deactivate()
            popoverTokens.activate()
        case .quota:
            popoverHistory.deactivate()
            popoverTokens.deactivate()
        }
    }

    nonisolated public static func orderedProviderIDs(for registry: ProviderRegistry) -> [ProviderID] {
        let pinned = registry.pinned
        let unpinned = registry.readers.keys
            .filter { !pinned.contains($0) }
            .sorted { $0.rawValue < $1.rawValue }
        return pinned + unpinned
    }

    /// Every registered provider in the user's order, on or off. Settings and History use this.
    public func orderedProviderIDs() -> [ProviderID] {
        providerSelection.order
    }

    /// The providers that are on, in the user's order. The popover uses this.
    public func activeProviderIDs() -> [ProviderID] {
        providerSelection.active
    }

    public func providerDisplayName(_ provider: ProviderID) -> String {
        if let name = registry.descriptors[provider]?.presentation.displayName {
            return name
        }
        if let name = KnownProviders.descriptor(for: provider)?.presentation.displayName {
            return name
        }
        return provider.rawValue.capitalized
    }

    public static func historyInputs(for registry: ProviderRegistry, order: [ProviderID]? = nil,
                                     off: Set<ProviderID> = [], expectedSeq: [ProviderID: Int] = [:]) -> HistoryInputs {
        let registered = (order ?? orderedProviderIDs(for: registry)).compactMap { provider -> HistoryProviderInput? in
            guard let desc = registry.descriptors[provider] else { return nil }
            return HistoryProviderInput(
                provider: provider,
                corePool: desc.presentation.corePool,
                pollInterval: desc.pollInterval,
                sessionAbsentMeansInactive: desc.presentation.showsInactiveSessionWhenAbsent
            )
        }
        let known = KnownProviders.descriptors.map { desc in
            HistoryProviderInput(
                provider: desc.provider,
                corePool: desc.presentation.corePool,
                pollInterval: desc.pollInterval,
                sessionAbsentMeansInactive: desc.presentation.showsInactiveSessionWhenAbsent
            )
        }
        return HistoryInputs(registered: registered, known: known, off: off, expectedSeq: expectedSeq)
    }

    func historyInputs() -> HistoryInputs {
        Self.historyInputs(for: registry, order: providerSelection.order, off: committedOff, expectedSeq: committedSeq)
    }

    func setHistoryStateForProbe(_ state: HistoryState, span: HistorySpan) {
        popoverHistory.setStateForProbe(state, span: span)
        popoverView = .history
    }

    func setHistoryAllLinesForProbe() {
        includesSessionLinesAtThirtyDaysForProbe = true
    }

    /// A probe render's Tokens view: its state, and the day whose readout it shows.
    func setTokensStateForProbe(_ state: TokensState, hover: TokensHover? = nil) {
        popoverTokens.setStateForProbe(state)
        tokensHoverForProbe = hover
        popoverView = .tokens
    }

    public init(
        coordinator: UsageCoordinator,
        registry: ProviderRegistry,
        clock: any WallClock = SystemWallClock(),
        sleeper: any Sleeper = SystemSleeper(),
        notificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        appNotificationCenter: NotificationCenter = .default,
        mouseDownMonitor: any GlobalMouseDownMonitoring = SystemGlobalMouseDownMonitor(),
        systemSleepState: SystemSleepState? = nil,
        userDefaults: UserDefaults? = nil,
        claudeDesktopSetup: (any ClaudeDesktopSetupRunning)? = nil,
        historyReader: (any UsageHistoryReading)? = nil,
        loginItem: LoginItemControl? = nil,
        diagnostics: (any RuntimeDiagnostics)? = nil,
        limitNotifications: (any LimitNotificationPosting)? = nil,
        loginItemFirstLaunchError: String? = nil,
        createStatusItem: Bool = true,
        statusBar: NSStatusBar = .system,
        startTimer: Bool = true,
        startObservation: Bool = true,
        quit: (@MainActor () -> Void)? = nil,
        providerSwitched: (@Sendable (ProviderID, Bool) async -> Void)? = nil,
        switchLog: (any ProviderSwitchRecording)? = nil,
        switchReader: (any ProviderSwitchReading)? = nil,
        tokenLedger: TokenLedger? = nil
    ) {
        self.coordinator = coordinator
        self.registry = registry
        let registered = Self.orderedProviderIDs(for: registry)
        let selection = userDefaults.map { ProviderSelectionSetting.read($0, registered: registered) }
            ?? .normalized(storedOrder: nil, storedOff: nil, registered: registered)
        self.providerSelection = selection
        self.hiddenCardRows = userDefaults.map { CardRowSetting.read($0, registered: registered) } ?? [:]
        self.onSince = userDefaults.map { ProviderSelectionSetting.readOnSince($0, registered: registered) } ?? [:]
        let savedSeq = userDefaults.map { ProviderSelectionSetting.readSwitchSeq($0, registered: registered) } ?? [:]
        self.switchSeq = savedSeq
        // At launch every saved number is finished: a step reserved by an earlier process never completes here.
        self.committedSeq = savedSeq
        self.committedOff = selection.off
        self.providerSwitched = providerSwitched
        self.switchLog = switchLog
        self.clock = clock
        // History lists providers in the stored order, as the popover does (Codex F4 on slice 1).
        self.popoverHistory = HistoryLoader(
            reader: historyReader,
            clock: clock,
            inputs: Self.historyInputs(for: registry, order: selection.order, off: selection.off, expectedSeq: savedSeq),
            switchReader: switchReader
        )
        self.popoverTokens = TokensLoader(ledger: tokenLedger)
        self.windowHistory = HistoryLoader(
            reader: historyReader,
            clock: clock,
            inputs: Self.historyInputs(for: registry, order: selection.order, off: selection.off, expectedSeq: savedSeq),
            switchReader: switchReader
        )
        self.sleeper = sleeper
        self.notificationCenter = notificationCenter
        self.appNotificationCenter = appNotificationCenter
        self.mouseDownMonitor = mouseDownMonitor
        self.systemSleepState = systemSleepState
        self.userDefaults = userDefaults
        self.claudeDesktopSetup = claudeDesktopSetup
        self.loginItem = loginItem
        self.diagnostics = diagnostics
        self.limitNotifications = limitNotifications
        self.limitNotificationsEnabled = userDefaults.map(LimitNotificationSetting.isEnabled) ?? true
        self.loginItemStatus = loginItem?.status()
        if let loginItemFirstLaunchError {
            self.loginItemError = "Could not add Quota Finch to Login Items when it first ran: \(loginItemFirstLaunchError)"
        } else {
            self.loginItemError = nil
        }
        self.quitHandler = quit ?? { NSApp?.terminate(nil) }
        self.statusBar = statusBar
        let loaded = registry.descriptors[.claude].flatMap { ClaudeSource(rawValue: $0.source.rawValue) }
        self.savedClaudeSource = userDefaults.map { ClaudeSourceSetting.read($0).effective } ?? (loaded ?? .cli)

        if let stored = userDefaults?.string(forKey: Self.appearanceSettingsKey),
           let pref = AppearancePreference(rawValue: stored) {
            self.savedAppearance = pref
        } else {
            self.savedAppearance = .system
        }

        self.currentBarImage = IconRenderer.finchTemplateImage()
        self.currentTitle = ""
        self.currentAccessibility = "Quota Finch — open usage"

        if createStatusItem {
            setupUI()
        }
        if startObservation {
            startObserving()
        }
        startObservingWake()
        if let systemSleepState {
            startObservingWillSleep(systemSleepState)
        }
        startObservingAppearance()
        startObservingPopoverClose()
        startObservingClockChange()
        if startObservation {
            startObservingNetwork()
        }
        if startTimer {
            self.startTimer()
        }

        // The launch read. With the switch on and no answer yet, it asks macOS once.
        refreshLimitNotificationPermission()

        if startObservation {
            // Kick off initial scheduled refresh
            Task { [coordinator] in
                await coordinator.refresh(nil, intent: .scheduled)
            }
        }
    }

    // MARK: - Provider selection

    /// Polarity: **on**, the checkbox's meaning. The selection is written and published before this returns,
    /// so the checkbox shows the click at once. The coordinator change follows on one serial chain, in click
    /// order. Each step captures this click's provider and Bool, never a whole selection.
    public func setProvider(_ provider: ProviderID, on: Bool) {
        let next = providerSelection.setting(provider, on: on)
        guard next != providerSelection else { return }
        providerSelection = next
        // A saved count at Int.max (hand-edited) repeats rather than traps. The fold reads the repeat as a gap.
        let current = switchSeq[provider] ?? 0
        let (advanced, overflow) = current.addingReportingOverflow(1)
        let seq = overflow ? current : advanced
        switchSeq[provider] = seq
        if let userDefaults {
            ProviderSelectionSetting.writeSwitchSeq(switchSeq, to: userDefaults)
            // The marker goes before the selection: a quit between them must not leave the provider stored on with
            // no marker, or the launch sets no cutoff and an old snapshot shows as current (Codex P2, PR #19).
            if on {
                let pending = ProviderSelectionSetting.readOnPending(userDefaults, registered: next.order)
                ProviderSelectionSetting.writeOnPending(pending.union([provider]), to: userDefaults)
            }
            ProviderSelectionSetting.write(next, to: userDefaults)
        }
        if !on {
            // No recovery read may start in the gap before the coordinator commits the off.
            clearRecovery(for: provider)
        }
        pendingSwitches[provider, default: 0] += 1
        updateUI(states: currentStates)

        let previous = switchChain
        switchChain = Task { [weak self] in
            await previous?.value
            await self?.applySwitch(provider, on: on, seq: seq)
        }
    }

    /// Polarity: **shown**, the switch's meaning. Published, then written, on the main actor with no suspension
    /// between, so a click cannot be lost. A row the provider does not own is not a switch and changes nothing.
    public func setCardRow(_ row: CardRow, for provider: ProviderID, shown: Bool) {
        guard CardRow.rows(for: provider).contains(row) else { return }
        var next = hiddenCardRows
        if shown {
            next[provider]?.remove(row)
            if next[provider]?.isEmpty == true { next[provider] = nil }
        } else {
            next[provider, default: []].insert(row)
        }
        hiddenCardRows = next
        if let userDefaults { CardRowSetting.write(next, to: userDefaults) }
    }

    public func moveProviders(fromOffsets source: IndexSet, toOffset destination: Int) {
        providerSelection = providerSelection.moving(fromOffsets: source, toOffset: destination)
        if let userDefaults { ProviderSelectionSetting.write(providerSelection, to: userDefaults) }
        popoverHistory.setInputs(historyInputs())
        windowHistory.setInputs(historyInputs())
        // The icon's label lists providers in this order.
        refreshAttention()
    }

    /// Awaits the tail of the switch chain, including clicks queued while it waits. It does not await an
    /// enable read.
    func drainProviderSwitches() async {
        while let tail = switchChain {
            await tail.value
            if switchChain == tail { return }
        }
    }

    private func applySwitch(_ provider: ProviderID, on: Bool, seq: Int) async {
        let committedAt: Date
        if on {
            committedAt = await coordinator.setProviderOff(provider, false)
            onSince[provider] = committedAt
            if let userDefaults { ProviderSelectionSetting.writeOnSince(onSince, to: userDefaults) }
            await providerSwitched?(provider, true)
        } else {
            // The coordinator cancels the read before the supervisor is suspended. In the other order, the
            // supervisor's CancellationError would land while the flight is still set, and the coordinator would
            // write a "cancelled" sample (`UsageCoordinator.refreshOne`, the CancellationError branch and the
            // sample append after it).
            committedAt = await coordinator.setProviderOff(provider, true)
            await providerSwitched?(provider, false)
        }
        do {
            try switchLog?.append(ProviderSwitchRecord(t: committedAt, provider: provider, on: on, seq: seq))
        } catch {
            let errnoText = (error as? POSIXError).map { "errno \($0.code.rawValue)" }
            diagnostics?.record(.failure(provider, reason: .switchRecordWriteFailed, detail: errnoText))
        }
        // No await since the append: History's inputs move with the log, so they agree unless the append failed.
        if on { committedOff.remove(provider) } else { committedOff.insert(provider) }
        committedSeq[provider] = seq
        popoverHistory.setInputs(historyInputs())
        windowHistory.setInputs(historyInputs())
        diagnostics?.logInfo("provider=\(provider.rawValue) switched=\(on ? "on" : "off")")
        if on {
            startEnableRead(provider)
        }

        let remaining = (pendingSwitches[provider] ?? 1) - 1
        if remaining > 0 {
            pendingSwitches[provider] = remaining
        } else {
            pendingSwitches[provider] = nil
            // Only the last queued step clears the marker, so a quit with a later click still queued keeps it.
            if let userDefaults {
                let pending = ProviderSelectionSetting.readOnPending(userDefaults, registered: providerSelection.order)
                ProviderSelectionSetting.writeOnPending(pending.subtracting([provider]), to: userDefaults)
            }
        }
        updateUI(states: currentStates)
    }

    /// A scheduled read, not a Refresh: it respects Retry-After, the minimum interval, generic backoff and the
    /// sleep gate, as the design requires for turning a provider back on. A later off cancels it through the
    /// coordinator, so no handle is kept for that.
    private func startEnableRead(_ provider: ProviderID) {
        latestEnableRead = Task { [weak self, coordinator] in
            let result = await coordinator.refreshOne(provider, intent: .scheduled)
            self?.handleEnableRead(provider, result)
        }
    }

    private func handleEnableRead(_ provider: ProviderID, _ result: UsageCoordinator.ProviderRefreshResult) {
        // Every other outcome ends any retry: a read admitted after the On commit is already running (.inFlight), the
        // next timer tick reads it after sleep or a dark wake (.automaticReadsPaused), a later off reached the
        // coordinator first (.providerOff), or the read ran.
        if recordEnableRetry(provider, result) {
            scheduleTimer(after: nextTimerDelay())
        }
    }

    /// Keeps a retry for a read denied by a deadline gate, and returns whether it did. Read as soon as every gate
    /// allows, not at the next five-minute tick. The denial names only the first gate that refused, so the retry aims
    /// at the combined floor of the denial's state.
    private func recordEnableRetry(_ provider: ProviderID, _ result: UsageCoordinator.ProviderRefreshResult) -> Bool {
        switch result {
        case .denied(.backoff, let state), .denied(.rateLimited, let state), .denied(.minimumInterval, let state):
            let now = clock.now
            pendingEnableRetries[provider] = registry.descriptors[provider]
                .flatMap { Self.nextScheduledReadFloor(state: state, descriptor: $0, now: now) }
                ?? now.addingTimeInterval(0.5)  // No floor applies at this moment: retry at once, as before F5.
            return true
        default:
            pendingEnableRetries[provider] = nil
            return false
        }
    }

    /// Retries each provider whose enable retry is due, one at a time, before the tick's own read. A deadline denial
    /// keeps the retry at its new floor. Any other outcome ends it. Runs inside the timer task, so it never
    /// reschedules: the tick does that once at its end.
    private func runDueEnableRetries() async {
        let now = clock.now
        // An off provider's retry ends here too: the coordinator refuses it with .providerOff.
        for (provider, retryAt) in pendingEnableRetries where retryAt <= now {
            _ = recordEnableRetry(provider, await coordinator.refreshOne(provider, intent: .scheduled))
        }
    }

    deinit {
        observationTask?.cancel()
        timerTask?.cancel()
        wakeObserver?.remove()
        willSleepObserver?.remove()
        appearanceObserver?.remove()
        distributedAppearanceObserver?.remove()
        popoverCloseObserver?.remove()
        clockChangeObserver?.remove()
        attentionDeadlineTask?.cancel()
        outsideMouseDownMonitor?.stop()
        for (_, recovery) in pendingRecoveries {
            recovery.workTask?.cancel()
            recovery.timerTask?.cancel()
        }
        pendingRecoveries.removeAll()
        pathMonitor?.cancel()
        let about = aboutWindowController
        aboutWindowController = nil
        let settings = settingsWindowController
        settingsWindowController = nil
        Task { @MainActor in
            about?.close()
            settings?.close()
        }
    }

    private func setupUI() {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.appearance = resolvedAppearance
        let hosting = NSHostingController(
            rootView: SingleProviderPopoverView(model: self, maxPopoverHeight: 600)
        )
        // The popover's size is synchronised at show time (b0d46cf) but nothing tracked it
        // afterwards: opening a Details disclosure on the last provider grew the SwiftUI content
        // inside a fixed frame and the new rows fell below the edge (Mark, 21 Sep 2026, ~22:55).
        // With this option the hosting controller publishes its ideal size as preferredContentSize
        // and NSPopover follows it; the view's maxPopoverHeight still bounds the growth.
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        popover.contentSize = NSSize(width: 420, height: hosting.view.fittingSize.height)
        self.popover = popover

        let item = statusBar.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.imagePosition = .imageOnly
            button.image = currentBarImage
            button.title = ""
            button.target = self
            button.action = #selector(statusItemClicked)
            button.setAccessibilityLabel(currentAccessibility)
            let badge = AttentionBadgeView(frame: button.bounds)
            badge.autoresizingMask = [.width, .height]
            badge.imageScaling = .scaleNone
            badge.imageAlignment = .alignCenter
            badge.isHidden = true
            button.addSubview(badge)
            attentionBadgeView = badge
        }
        self.statusItem = item
    }

    func startObserving() {
        guard observationTask == nil else { return }
        observationTask = Task { [weak self, coordinator] in
            let stream = await coordinator.observe()
            for await states in stream {
                guard let self else { break }
                self.updateUI(states: states)
            }
        }
    }

    func stopObserving() async {
        let task = observationTask
        observationTask = nil
        task?.cancel()
        await task?.value
    }

    private func startObservingWake() {
        let token = notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self, systemSleepState] _ in
            // Synchronous wake transition must precede queuing recovery on @MainActor, ensuring
            // recovery reads observe .awake. Referencing the September 19 dark-wake evidence and
            // the 2026-09-06 Wi-Fi recovery behavior.
            systemSleepState?.systemDidWake()
            Task { @MainActor [weak self] in
                // The icon first, from what is in memory. A deadline that passed in sleep may not have fired yet, and
                // a recovery read that is not admitted publishes nothing (Codex plan re-check N1, 12 Dec 2026).
                self?.refreshAttention()
                // Wake queues recovery reads, stopping on success. Transport failures retry at growing gaps
                // [30, 60, 120]s without counting against failure ramp (3 Oct 2026, wake retry plan).
                // Non-transport failures retain the two-read budget. Wi-Fi is not routable for a few seconds
                // after the lid opens (measured 2026-09-06 after half a day closed), and on 3 Oct 2026 name
                // lookup lagged 69-158 s behind wake; the last transport retry lands at about 210 s. NWPathMonitor
                // does not cover this: the path reports .satisfied on wake without ever having reported .unsatisfied,
                // so there is no transition to fire on.
                self?.refreshAfterConnectivityGap()
            }
        }
        wakeObserver = WakeObserverBox(center: notificationCenter, token: token)
    }

    private func startObservingWillSleep(_ sleepState: SystemSleepState) {
        let token = notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { [sleepState] _ in
            sleepState.systemWillSleep()
        }
        willSleepObserver = WakeObserverBox(center: notificationCenter, token: token)
    }

    // After a reboot the app launches before Wi-Fi associates, so every provider read
    // fails with -1009 and lands on a 300s backoff. Nothing tells the app the network
    // came back, so the menu stayed stale until Mark clicked Refresh (2026-09-06).
    private func startObservingNetwork() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasSatisfied = self.wasNetworkSatisfied
                self.wasNetworkSatisfied = satisfied
                guard satisfied, !wasSatisfied else { return }
                self.refreshAfterConnectivityGap()
            }
        }
        monitor.start(queue: DispatchQueue(label: "dev.markma.usagebar.path"))
        pathMonitor = monitor
    }

    // Connectivity recovery:
    // One production refresh algorithm exposing typed ProviderRefreshResult.
    // Per-provider recovery tracking with two handles: workTask and timerTask.
    // Coalesce active requests only. Stop immediately on healthy read (.live).
    // Transport failures retry at growing gaps [30, 60, 120]s without consuming the failure ramp
    // or budget (3 Oct 2026, wake retry plan). Episode bounds: four owned reads for an all-transport
    // episode, five when it mixes failure kinds, two for non-transport only. Non-transport failures
    // budget two completed owned recovery reads per active request; denials preserve budget.
    public func refreshAfterConnectivityGap(for targetProvider: ProviderID? = nil) {
        let providers: [ProviderID]
        if let targetProvider {
            providers = [targetProvider]
        } else {
            providers = Array(registry.descriptors.keys)
        }
        let off = providerSelection.off

        for provider in providers where !off.contains(provider) {
            if pendingRecoveries[provider] != nil {
                // Coalesce active requests only. Do not cancel ongoing work or sleep, do not replenish budget.
                continue
            }
            startRecovery(for: provider)
        }
    }

    private func startRecovery(for provider: ProviderID) {
        nextRecoveryGeneration &+= 1
        let generation = nextRecoveryGeneration
        let recovery = PendingRecovery(
            generation: generation,
            budget: 2,
            transportRetries: 0,
            workTask: nil,
            timerTask: nil
        )
        pendingRecoveries[provider] = recovery
        dispatchRecoveryWork(for: provider, generation: generation)
    }

    private func dispatchRecoveryWork(for provider: ProviderID, generation: UInt64) {
        guard var recovery = pendingRecoveries[provider], recovery.generation == generation else {
            return
        }
        recovery.workTask?.cancel()
        let coordinator = self.coordinator
        let clock = self.clock
        let beforeObserve = recoveryBeforeObserve
        let didObserve = recoveryDidObserve

        let workTask = Task { [weak self, coordinator, clock] in
            let result = await coordinator.refreshOne(provider, intent: .wake)
            if Task.isCancelled { return }

            switch result {
            case .cancelled, .unregistered, .superseded:
                guard let self else { return }
                guard let current = self.pendingRecoveries[provider], current.generation == generation else { return }
                self.clearRecovery(for: provider)

            case .completed(let state):
                guard let self else { return }
                guard let current = self.pendingRecoveries[provider], current.generation == generation else { return }
                if state.status == .live {
                    self.clearRecovery(for: provider)
                } else {
                    var updated = current
                    if state.isCurrentTransportFailure, updated.transportRetries < Self.transportRetryGaps.count {
                        let gap = Self.transportRetryGaps[updated.transportRetries]
                        updated.transportRetries += 1
                        self.pendingRecoveries[provider] = updated
                        let delay = max(self.computeRecoveryDelay(for: provider, state: state, now: clock.now), gap)
                        self.scheduleRecoveryTimer(for: provider, generation: generation, delay: delay)
                    } else if state.isCurrentTransportFailure {
                        self.clearRecovery(for: provider)
                    } else {
                        updated.budget -= 1
                        if updated.budget <= 0 {
                            self.clearRecovery(for: provider)
                        } else {
                            self.pendingRecoveries[provider] = updated
                            let delay = self.computeRecoveryDelay(for: provider, state: state, now: clock.now)
                            self.scheduleRecoveryTimer(for: provider, generation: generation, delay: delay)
                        }
                    }
                }

            case .denied(let reason, let state):
                switch reason {
                case .automaticReadsPaused, .providerOff:
                    guard let self else { return }
                    guard let current = self.pendingRecoveries[provider], current.generation == generation else { return }
                    self.clearRecovery(for: provider)

                case .inFlight:
                    await beforeObserve?()
                    if Task.isCancelled { return }
                    let stream = await coordinator.observe()
                    didObserve?()
                    var terminalState: ProviderState?
                    for await states in stream {
                        if Task.isCancelled { break }
                        guard let pState = states[provider] else {
                            break
                        }
                        if !pState.isRefreshing {
                            terminalState = pState
                            break
                        }
                    }

                    if Task.isCancelled { return }

                    guard let self else { return }
                    guard let current = self.pendingRecoveries[provider], current.generation == generation else { return }
                    guard let terminalState else {
                        self.clearRecovery(for: provider)
                        return
                    }
                    if terminalState.status == .live {
                        self.clearRecovery(for: provider)
                    } else {
                        let delay = self.computeRecoveryDelay(for: provider, state: terminalState, now: clock.now)
                        if delay <= 0 {
                            self.dispatchRecoveryWork(for: provider, generation: generation)
                        } else {
                            self.scheduleRecoveryTimer(for: provider, generation: generation, delay: delay)
                        }
                    }

                case .minimumInterval, .rateLimited, .backoff:
                    guard let self else { return }
                    guard let current = self.pendingRecoveries[provider], current.generation == generation else { return }
                    let delay = self.computeRecoveryDelay(for: provider, reason: reason, state: state, now: clock.now)
                    self.scheduleRecoveryTimer(for: provider, generation: generation, delay: delay)
                }
            }
        }

        recovery.workTask = workTask
        pendingRecoveries[provider] = recovery
    }

    private func scheduleRecoveryTimer(for provider: ProviderID, generation: UInt64, delay: TimeInterval) {
        guard var recovery = pendingRecoveries[provider], recovery.generation == generation else { return }
        recovery.timerTask?.cancel()

        let sleeper = self.sleeper
        // A live Retry-After is not bounded by the persisted-state load sanitizer. Sleep
        // at most a day, then recheck admission against the unchanged actual deadline.
        // This also bounds conversion when a provider sends an extreme finite delta.
        let duration = Duration.seconds(min(max(delay, 0), 86_400))
        let beforeDispatch = recoveryBeforeTimerDispatch
        let coordinator = self.coordinator

        recovery.timerTask = Task { [weak self, sleeper, coordinator] in
            do {
                try await sleeper.sleep(for: duration)
            } catch is CancellationError {
                return
            } catch {
                // SystemSleeper currently only cancels; another Sleeper can fail independently.
                // Clear only this request so a later connectivity event can retry it.
                let cleared = self?.clearFailedRecovery(for: provider, generation: generation) ?? false
                if cleared { await coordinator.recordRecoveryTimerFailure(provider) }
                return
            }

            await beforeDispatch?()
            guard !Task.isCancelled else { return }
            guard let self else { return }
            guard let current = self.pendingRecoveries[provider], current.generation == generation else { return }
            self.pendingRecoveries[provider]?.timerTask = nil
            self.dispatchRecoveryWork(for: provider, generation: generation)
        }
        pendingRecoveries[provider] = recovery
    }

    private func clearFailedRecovery(for provider: ProviderID, generation: UInt64) -> Bool {
        guard pendingRecoveries[provider]?.generation == generation else { return false }
        clearRecovery(for: provider)
        return true
    }

    func clearRecovery(for provider: ProviderID) {
        if let recovery = pendingRecoveries.removeValue(forKey: provider) {
            recovery.workTask?.cancel()
            recovery.timerTask?.cancel()
        }
    }

    /// Computes the delay for user and wake recovery attempts.
    /// Differs from `nextScheduledReadFloor`: since 3 Oct 2026, wake reads are admitted through generic
    /// backoff while keeping the deadline (user refreshes still clear it); recovery also evaluates the
    /// wake-only completion floor (`Scheduling.swift:59-66`), whereas `nextScheduledReadFloor` evaluates only
    /// the gates a scheduled read must pass and excludes the completion floor.
    private func computeRecoveryDelay(
        for provider: ProviderID,
        reason: DenialReason? = nil,
        state: ProviderState,
        now: Date
    ) -> TimeInterval {
        let descriptor = registry.descriptors[provider]
        var targetDate: Date?

        if let reason {
            switch reason {
            case .minimumInterval(let until):
                targetDate = until
            case .rateLimited(let until):
                targetDate = until
            case .backoff(let until):
                targetDate = until
            case .inFlight, .automaticReadsPaused, .providerOff:
                break
            }
        }

        if let descriptor, descriptor.minimumInterval > 0 {
            if let lastCompleted = state.lastCompleted, lastCompleted <= now {
                let completionFloor = lastCompleted.addingTimeInterval(descriptor.minimumInterval)
                if completionFloor > now {
                    targetDate = max(targetDate ?? completionFloor, completionFloor)
                }
            }
            if let lastAttempt = state.lastAttempt, lastAttempt <= now {
                let attemptFloor = lastAttempt.addingTimeInterval(descriptor.minimumInterval)
                if attemptFloor > now {
                    targetDate = max(targetDate ?? attemptFloor, attemptFloor)
                }
            }
        }

        if let notBefore = state.notBefore, notBefore > now {
            targetDate = max(targetDate ?? notBefore, notBefore)
        }

        guard let targetDate, targetDate > now else {
            return 0
        }
        return targetDate.timeIntervalSince(now)
    }

    public var isRecoveryPending: Bool {
        !pendingRecoveries.isEmpty
    }

    public func isRecoveryPending(for provider: ProviderID) -> Bool {
        pendingRecoveries[provider] != nil
    }

    public func pendingRecoveryBudget(for provider: ProviderID) -> Int? {
        pendingRecoveries[provider]?.budget
    }

    public func pendingRecoveryGeneration(for provider: ProviderID) -> UInt64? {
        pendingRecoveries[provider]?.generation
    }

    // Lets cancellation tests await the actual timer's completion before inspecting dispatch effects.
    func pendingRecoveryTimer(for provider: ProviderID) -> Task<Void, Never>? {
        pendingRecoveries[provider]?.timerTask
    }

    private func startObservingAppearance() {
        let token = notificationCenter.addObserver(
            forName: Self.appearanceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.performAppearanceChange()
            }
        }
        appearanceObserver = WakeObserverBox(center: notificationCenter, token: token)

        if notificationCenter === NSWorkspace.shared.notificationCenter {
            let distToken = DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.performAppearanceChange()
                }
            }
            distributedAppearanceObserver = WakeObserverBox(center: DistributedNotificationCenter.default(), token: distToken)
        }
    }

    // A `.transient` popover closes on a click in another app until the gear `Menu` in
    // `FieldNotesPopoverView` has been opened once; after that the click leaves it up (Mark's
    // screenshots, 2026-09-14 20:15 and 2026-09-16 12:55). The 15 Sep fix waited for
    // `didResignActiveNotification`, which that click never posts: a workspace activation watcher
    // saw zero events across the whole gesture (2026-09-16 13:00,
    // `scratch/two-defects-install-evidence-2026-09-16/activation-watch-1.txt`). So while the popover
    // is shown Finch watches for the outside mouse-down itself. Clicks inside the popover and on the
    // status item are local events and never reach a global monitor.
    private func startWatchingOutsideMouseDown() {
        guard outsideMouseDownMonitor == nil else { return }
        guard let token = mouseDownMonitor.start({ [weak self] in
            guard let self, let popover = self.popover, popover.isShown else { return }
            popover.performClose(nil)
        }) else { return }
        outsideMouseDownMonitor = MouseDownMonitorBox(monitor: mouseDownMonitor, token: token)
    }

    private func stopWatchingOutsideMouseDown() {
        outsideMouseDownMonitor?.stop()
        outsideMouseDownMonitor = nil
    }

    // Every close path — toggle, transient, the monitor above — posts didClose, so the monitor's
    // removal keys off that rather than off each caller. Only the sender's identity crosses into
    // the actor closure: carrying the whole `Notification` in warns under strict concurrency.
    private func startObservingPopoverClose() {
        let token = appNotificationCenter.addObserver(
            forName: NSPopover.didCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let closedID = (note.object as? NSPopover).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let popover = self.popover, closedID == ObjectIdentifier(popover) else { return }
                self.stopWatchingOutsideMouseDown()
                self.selectPopoverView(.quota)
            }
        }
        popoverCloseObserver = WakeObserverBox(center: appNotificationCenter, token: token)
    }

    public var resolvedAppearance: NSAppearance? {
        savedAppearance.nsAppearance
    }

    public func selectAppearance(_ preference: AppearancePreference) {
        guard preference != savedAppearance else { return }
        savedAppearance = preference
        userDefaults?.set(preference.rawValue, forKey: Self.appearanceSettingsKey)
        applyAppearance()
    }

    private func applyAppearance() {
        let app = resolvedAppearance
        popover?.appearance = app
        aboutWindowController?.window?.appearance = app
        settingsWindowController?.window?.appearance = app
        historyWindowController?.window?.appearance = app
        onAppearanceChanged?(app)
    }

    public func showAbout() {
        closePopover()
        if aboutWindowController == nil {
            aboutWindowController = AboutWindowController(appearance: resolvedAppearance)
        } else {
            aboutWindowController?.window?.appearance = resolvedAppearance
        }
        if let controller = aboutWindowController {
            presentWindow(controller)
        }
    }

    /// The provider the Providers tab shows on its right. Set each time Settings opens.
    @Published public internal(set) var settingsSelectedProvider: ProviderID?

    /// Opens Settings on the tab it last showed. An open aimed at a provider lands on the Providers tab with that
    /// provider selected, on a new window or a reused one. Before 6 Nov a reused window stayed on General, so the
    /// all-off button opened a tab with no way to turn a provider on (Codex F3 on slice 1).
    public func showSettings(selecting provider: ProviderID? = nil) {
        closePopover()
        settingsSelectedProvider = provider ?? providerSelection.order.first
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(model: self, appearance: resolvedAppearance)
        } else {
            settingsWindowController?.window?.appearance = resolvedAppearance
        }
        if provider != nil {
            settingsWindowController?.selectProvidersTab()
        }
        if let controller = settingsWindowController {
            presentWindow(controller)
        }
    }

    /// The all-off popover's way back: Settings at the Providers tab (design, "The popover").
    public func showProvidersSettings() {
        showSettings(selecting: providerSelection.order.first)
    }

    public func showHistoryWindow(provider: ProviderID?, span: HistorySpan) {
        closePopover()
        historyWindowProvider = provider ?? activeProviderIDs().first ?? orderedProviderIDs().first
        if historyWindowController == nil {
            historyWindowController = HistoryWindowController(model: self, appearance: resolvedAppearance)
        } else {
            historyWindowController?.window?.appearance = resolvedAppearance
        }
        // The popover passes its own span. Days needs the 30-day History whatever that span is.
        windowHistory.activate(span: historyWindowShowsDays ? .month : span)
        if let controller = historyWindowController {
            presentWindow(controller)
        }
    }

    public func selectHistoryWindowProvider(_ provider: ProviderID) {
        historyWindowProvider = provider
    }

    public func selectHistoryWindowChoice(_ choice: HistoryWindowChoice) {
        switch choice {
        case .days:
            historyWindowShowsDays = true
            windowHistory.selectSpan(.month)
        case .span(let span):
            historyWindowShowsDays = false
            windowHistory.selectSpan(span)
        }
    }

    func historyWindowDidClose() {
        windowHistory.deactivate()
    }

    /// Evaluates the earliest gate deadline a scheduled read must pass (`Scheduling.swift:35-57`, `:68-75`):
    /// the latest of `notBefore`, the attempt floor (`lastAttempt + descriptor.minimumInterval`),
    /// and `nextAttemptAt`, or nil if no gate applies.
    /// Differs from `computeRecoveryDelay`: `computeRecoveryDelay` serves wake and user recoveries. Since
    /// 3 Oct 2026, wake reads are admitted through generic backoff while keeping the deadline (user refreshes
    /// still clear it); recovery also includes the wake-only completion floor (`Scheduling.swift:59-66`).
    /// A scheduled read never waits on the completion floor.
    nonisolated public static func nextScheduledReadFloor(
        state: ProviderState,
        descriptor: ReaderDescriptor,
        now: Date
    ) -> Date? {
        var candidates: [Date] = []

        if let notBefore = state.notBefore, notBefore > now {
            candidates.append(notBefore)
        }

        if let lastAttempt = state.lastAttempt, descriptor.minimumInterval > 0 {
            if lastAttempt <= now {
                let attemptFloor = lastAttempt.addingTimeInterval(descriptor.minimumInterval)
                if attemptFloor > now {
                    candidates.append(attemptFloor)
                }
            }
        }

        if let nextAttemptAt = state.nextAttemptAt, nextAttemptAt > now {
            candidates.append(nextAttemptAt)
        }

        return candidates.max()
    }

    public func settingsConnection(for provider: ProviderID, now: Date, timeZone: TimeZone = .current) -> SettingsConnectionViewModel {
        guard let desc = registry.descriptors[provider] else {
            return SettingsConnectionViewModel(
                lastSuccessfulSource: "None yet",
                lastSuccessfulRead: "Not yet",
                statusTitle: "Not configured",
                statusDetail: nil,
                statusHint: nil,
                isWarning: false,
                checkInterval: "—",
                nextCheck: nil,
                earlierProblem: nil,
                details: nil
            )
        }

        let state = currentStates[provider] ?? ProviderState()
        let displayName = desc.presentation.displayName
        let claudeSource = provider == .claude ? loadedClaudeSource : nil

        // 1. Last successful source and read
        let lastSuccessfulSource: String
        let lastSuccessfulRead: String
        if let lastSuccess = state.lastSuccess {
            lastSuccessfulSource = lastSuccess.sourceDisplayName
            let ageSec = max(0, now.timeIntervalSince(lastSuccess.at))
            lastSuccessfulRead = CoordinatorStatusItem.formatRelativeAge(ageSec)
        } else {
            lastSuccessfulSource = "None yet"
            lastSuccessfulRead = "Not yet"
        }

        // An off provider shows none of its old problems or account values: they describe checks Mark stopped. The
        // last good read keeps its date because that stays true (v1.3 design, "Mark's refinements to the mock").
        if providerSelection.off.contains(provider) {
            return SettingsConnectionViewModel(
                lastSuccessfulSource: lastSuccessfulSource,
                lastSuccessfulRead: lastSuccessfulRead,
                statusTitle: "Off",
                statusDetail: "Quota Finch does not check \(displayName) usage while it is off.",
                statusHint: "Tick \(displayName) in the list to start checking again.",
                isWarning: false,
                checkInterval: "None while off",
                nextCheck: nil,
                earlierProblem: nil,
                details: nil,
                isOff: true
            )
        }

        // 2. Status
        let statusTitle: String
        let statusDetail: String?
        let statusHint: String?
        let isWarning: Bool

        let snapshot = state.lastGood
        let isReadingExpired = snapshot.map { CoordinatorStatusItem.isReadingExpired($0, now: now) } ?? false

        switch state.status {
        case .refreshing:
            let block = CoordinatorStatusItem.readingStateBlock(hasSnapshot: snapshot != nil, hasEarlierRead: state.lastSuccess != nil, isExpired: isReadingExpired, isRefreshing: true)
            statusTitle = block?.title ?? "Refreshing usage…"
            statusDetail = block?.detail
            statusHint = block?.hint
            isWarning = false

        case .live:
            if isReadingExpired {
                let block = CoordinatorStatusItem.readingStateBlock(hasSnapshot: true, hasEarlierRead: state.lastSuccess != nil, isExpired: true, isRefreshing: false)
                statusTitle = block?.title ?? "Reading expired"
                statusDetail = block?.detail
                statusHint = block?.hint
                isWarning = false
            } else {
                statusTitle = "Working"
                statusDetail = nil
                statusHint = nil
                isWarning = false
            }

        case .idle:
            if snapshot == nil {
                let block = CoordinatorStatusItem.readingStateBlock(hasSnapshot: false, hasEarlierRead: state.lastSuccess != nil, isExpired: false, isRefreshing: false)
                statusTitle = block?.title ?? "No reading yet"
                statusDetail = block?.detail
                statusHint = block?.hint
                isWarning = false
            } else if isReadingExpired {
                let block = CoordinatorStatusItem.readingStateBlock(hasSnapshot: true, hasEarlierRead: state.lastSuccess != nil, isExpired: true, isRefreshing: false)
                statusTitle = block?.title ?? "Reading expired"
                statusDetail = block?.detail
                statusHint = block?.hint
                isWarning = false
            } else {
                statusTitle = "Waiting for the next check"
                statusDetail = nil
                statusHint = nil
                isWarning = false
            }

        case .unavailable, .authenticationRequired, .rateLimited, .failed:
            let failureBlock = CoordinatorStatusItem.failureStatusBlock(
                for: state.status,
                provider: provider,
                displayName: displayName,
                claudeSource: claudeSource,
                now: now
            )
            statusTitle = failureBlock?.title ?? Self.readFailedTitle
            statusDetail = failureBlock?.detail
            isWarning = true

            if let lastFailure = state.lastFailure, let lastCompleted = state.lastCompleted, lastFailure.at == lastCompleted {
                statusHint = CoordinatorStatusItem.failureAction(cause: lastFailure.cause, provider: provider, displayName: displayName, claudeSource: claudeSource, timeZone: timeZone)
            } else {
                statusHint = failureBlock?.hint
            }
        }

        // A failure, or an expired reading not already being refreshed (v1.3 plan, Task 6).
        let canRetryNow = state.status.isDiagnosticFailure || (isReadingExpired && state.status != .refreshing)

        // 3. Check interval and Next check
        let mins = max(1, Int(desc.pollInterval / 60))
        let checkInterval = "Every \(mins) minutes"

        let nextCheck: String?
        if systemSleepState?.automaticReadsAllowed == false {
            nextCheck = "Paused while the Mac sleeps"
        } else if let floor = CoordinatorStatusItem.nextScheduledReadFloor(state: state, descriptor: desc, now: now),
                  floor.timeIntervalSince(now) >= 60 {
            nextCheck = "No earlier than \(Self.shortTime(floor, in: timeZone))"
        } else {
            nextCheck = nil
        }

        // 4. Earlier problem
        let isFailure = state.status.isDiagnosticFailure
        let earlierProblem: EarlierProblemViewModel?
        if !isFailure, let lastFailure = state.lastFailure {
            let title = CoordinatorStatusItem.failureTitle(for: lastFailure.cause, provider: provider, claudeSource: claudeSource)
            let action = CoordinatorStatusItem.failureAction(cause: lastFailure.cause, provider: provider, displayName: displayName, claudeSource: claudeSource, timeZone: timeZone)
            earlierProblem = EarlierProblemViewModel(
                time: Self.shortTime(lastFailure.at, in: timeZone),
                title: title,
                action: action,
                footnote: "Since Quota Finch started"
            )
        } else {
            earlierProblem = nil
        }

        // 5. Details
        let details = state.lastFailure?.detail

        // Shown through a failure or an expired reading: "Last successful read" above says when it was true (Mark,
        // 7 Oct 2026).
        let creditsText: String?
        if let snapshot = state.lastGood,
           let credits = snapshot.credits {
            switch credits {
            case .balance(let raw):
                creditsText = CoordinatorStatusItem.creditBalanceText(raw)
            case .notReported:
                creditsText = "Not reported"
            case .unlimited:
                creditsText = "Unlimited"
            case .noCredits:
                creditsText = "No credits"
            }
        } else {
            creditsText = nil
        }

        // Shown through a failed or expired read, because the age line says when it was true (Mark, 7 Oct 2026).
        let freeResetsText = CoordinatorStatusItem.freeResetsSettingsText(state.lastGood?.freeResets, now: now, timeZone: timeZone)
        let cloudCreditText = CoordinatorStatusItem.cloudCreditSettingsText(state.lastGood?.cloudCredit, now: now, timeZone: timeZone)
        let purchasedCreditText = CoordinatorStatusItem.purchasedCreditSettingsText(state.lastGood?.purchasedCredit)
        let monthlySpendText = CoordinatorStatusItem.monthlySpendSettingsText(state.lastGood?.monthlySpend)

        return SettingsConnectionViewModel(
            lastSuccessfulSource: lastSuccessfulSource,
            lastSuccessfulRead: lastSuccessfulRead,
            statusTitle: statusTitle,
            statusDetail: statusDetail,
            statusHint: statusHint,
            isWarning: isWarning,
            checkInterval: checkInterval,
            nextCheck: nextCheck,
            earlierProblem: earlierProblem,
            details: details,
            creditsText: creditsText,
            freeResetsText: freeResetsText,
            cloudCreditText: cloudCreditText,
            purchasedCreditText: purchasedCreditText,
            monthlySpendText: monthlySpendText,
            canRetryNow: canRetryNow
        )
    }

    // Plain action per cause for connection status in Settings.
    // Each comment below explains why the action fits the cause and why transport and payload are kept apart (the 2026-09-02 collapse, CLAUDE.md).
    public static func failureAction(
        cause: ProviderFailureCause,
        provider: ProviderID,
        displayName: String? = nil,
        claudeSource: ClaudeSource? = nil,
        timeZone: TimeZone = .current
    ) -> String {
        let name = displayName ?? provider.rawValue.capitalized
        switch cause {
        case .unavailable(let reason):
            // Fits .unavailable because it directs the user to make the provider available (start app, sign in, or grant keychain access).
            return unavailabilityHint(provider: provider, reason: reason, displayName: displayName, claudeSource: claudeSource)

        case .authenticationRequired(let remedy):
            // Fits .authenticationRequired because remedy contains the direct instruction to sign in or re-authenticate.
            return remedy

        case .rateLimited(let until):
            // Fits .rateLimited because it communicates the provider-requested backoff deadline and reassures that Finch will resume automatically.
            let timeStr = Self.shortTime(until, in: timeZone)
            return "Quota Finch waits until \(timeStr), as \(name) asked. It checks again after that."

        case .transport:
            // Fits .transport because unreachable socket or network error is an environment/reachability issue, kept distinct from payload corruption.
            if provider == .antigravity {
                return "Check that Antigravity is running. Quota Finch could not reach \(name) and tries again by itself."
            } else {
                return "Check your network. Quota Finch could not reach \(name) and tries again by itself."
            }

        case .timedOut:
            // Fits .timedOut because it indicates latency/hanging rather than structural mismatch, with Finch auto-retrying.
            return "Quota Finch tries again by itself. \(name) did not answer in time."

        case .invalidPayload, .unsupportedPayload:
            // Fits payload errors because it indicates upstream response format drift or corruption, kept apart from network transport failures (the 2026-09-02 collapse).
            return "Refresh. \(name) answered in a shape Quota Finch does not understand. If it keeps happening, the provider's reply may have changed."

        case .unknown:
            // Fits .unknown because the specific error is unrecognized, pointing user to manual refresh and raw detail text.
            return "Refresh. Something unexpected stopped the read, and the details are below."
        }
    }

    public static func failureTitle(for cause: ProviderFailureCause, provider: ProviderID, claudeSource: ClaudeSource? = nil) -> String {
        switch cause {
        case .unavailable(let reason):
            return unavailabilityNoticeTitle(reason, claudeSource: claudeSource)
        case .authenticationRequired:
            return signInRequiredTitle
        case .rateLimited:
            return rateLimitedTitle
        case .transport, .invalidPayload, .unsupportedPayload, .timedOut, .unknown:
            return readFailedTitle
        }
    }

    public static func failureStatusBlock(
        for status: ProviderStatus,
        provider: ProviderID,
        displayName: String,
        claudeSource: ClaudeSource?,
        now: Date
    ) -> ProviderStatusBlockViewModel? {
        switch status {
        case .unavailable(let reason):
            return ProviderStatusBlockViewModel(
                title: CoordinatorStatusItem.unavailabilityNoticeTitle(reason, claudeSource: claudeSource),
                detail: CoordinatorStatusItem.unavailabilityDetail(reason, provider: provider, claudeSource: claudeSource),
                hint: CoordinatorStatusItem.unavailabilityHint(provider: provider, reason: reason, displayName: displayName, claudeSource: claudeSource),
                isWarning: true
            )
        case .authenticationRequired(let remedy):
            return ProviderStatusBlockViewModel(
                title: signInRequiredTitle,
                detail: "Authentication failed",
                hint: remedy,
                isWarning: true
            )
        case .rateLimited(let until):
            let remaining = max(0, Int(until.timeIntervalSince(now)))
            return ProviderStatusBlockViewModel(
                title: rateLimitedTitle,
                detail: "Retrying in \(remaining)s",
                hint: "Usage endpoint rate limit reached.",
                isWarning: true
            )
        case .failed(let message):
            return ProviderStatusBlockViewModel(
                title: readFailedTitle,
                detail: message,
                hint: "Could not retrieve usage.",
                isWarning: true
            )
        case .idle, .live, .refreshing:
            return nil
        }
    }

    /// The popover shows a Claude transport failure's plain sentence; Settings keeps the helper's step name in front
    /// of it for debugging (Mark's decision, 3 Oct 2026; plan 2026-10-03-popover-claude-failure-sentence.md). Only the
    /// two steps that carry a sentence are shortened, and only when the rest is text the app's own formatter gives,
    /// so an unexpected message is shown whole rather than cut.
    /// A Cloudflare challenge is a bare step name with one known cause, so the popover says it in words and Settings
    /// keeps the step name, the same split (Mark, 12 Nov 2026).
    nonisolated static func popoverFailureDetail(_ message: String) -> String {
        if message == "claude_desktop_organizations_cloudflare_challenge" || message == "claude_desktop_usage_cloudflare_challenge" {
            return "Cloudflare blocked the request. A VPN can cause this."
        }
        for prefix in ["claude_desktop_organizations_transport: ", "claude_desktop_usage_transport: "]
        where message.hasPrefix(prefix) {
            let sentence = String(message.dropFirst(prefix.count))
            if UsageHTTPTransportMechanics.isLoadDataFailureDetail(sentence) { return sentence }
        }
        return message
    }

    /// `hasEarlierRead` has no default, so a caller cannot forget it and bring back "No reading yet" beside
    /// "Last successful read" (Fable P3-1, 7 Oct 2026).
    public static func readingStateBlock(
        hasSnapshot: Bool,
        hasEarlierRead: Bool,
        isExpired: Bool,
        isRefreshing: Bool
    ) -> ProviderStatusBlockViewModel? {
        if !hasSnapshot {
            if isRefreshing {
                return ProviderStatusBlockViewModel(
                    title: "Refreshing usage…",
                    detail: "Updating quota from provider.",
                    hint: nil,
                    isWarning: false
                )
            } else if hasEarlierRead {
                // The numbers were withdrawn after a failure, or the provider was turned off and on. Neither path
                // records which, so the words name no cause.
                return ProviderStatusBlockViewModel(
                    title: "No current reading",
                    detail: "Waiting for the next read.",
                    hint: nil,
                    isWarning: false
                )
            } else {
                return ProviderStatusBlockViewModel(
                    title: "No reading yet",
                    detail: "Waiting for usage data.",
                    hint: nil,
                    isWarning: false
                )
            }
        } else if isExpired {
            if isRefreshing {
                return ProviderStatusBlockViewModel(
                    title: "Refreshing usage…",
                    detail: "Updating quota from provider.",
                    hint: nil,
                    isWarning: false
                )
            } else {
                return ProviderStatusBlockViewModel(
                    title: "Reading expired",
                    detail: "The cached usage reading has expired.",
                    hint: "Refresh to fetch current usage.",
                    isWarning: false
                )
            }
        } else {
            return nil
        }
    }

    public func closePopover() {
        if let popover, popover.isShown {
            popover.performClose(nil)
        }
    }

    public func quitAction() {
        quitHandler()
    }

    public func setQuitAction(_ action: @escaping @MainActor () -> Void) {
        self.quitHandler = action
    }

    public func performAppearanceChange() {
        applyAppearance()
    }

    public func nextTimerDelay(at now: Date? = nil) -> TimeInterval {
        if let systemSleepState, !systemSleepState.automaticReadsAllowed {
            return 300
        }
        let referenceTime = now ?? clock.now
        var minDelay: TimeInterval = 300
        for (provider, retryAt) in pendingEnableRetries where !providerSelection.off.contains(provider) {
            minDelay = min(minDelay, max(0.5, retryAt.timeIntervalSince(referenceTime)))
        }
        for (provider, state) in currentStates where !providerSelection.off.contains(provider) {
            if state.isRefreshing {
                continue
            }
            if state.nextAttemptAt != nil {
                guard let descriptor = registry.descriptors[provider] else { continue }
                // Since 3 Oct a wake read keeps the deadline, so it can be past while a floor or notBefore still refuses the read (Codex review C1).
                let target = Self.nextScheduledReadFloor(state: state, descriptor: descriptor, now: referenceTime) ?? referenceTime
                let remaining = max(0.5, target.timeIntervalSince(referenceTime))
                if remaining < minDelay {
                    minDelay = remaining
                }
            }
        }
        return minDelay
    }

    private func startTimer() {
        scheduleTimer(after: nextTimerDelay())
    }

    func scheduleTimer(after delay: TimeInterval) {
        scheduledDelays.append(delay)
        if scheduledDelays.count > 16 {
            scheduledDelays.removeFirst(scheduledDelays.count - 16)
        }
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            await self.performTimerTick()
        }
    }

    public func performTimerTick() async {
        guard !isTicking else { return }
        isTicking = true
        defer { isTicking = false }
        await runDueEnableRetries()
        // All off: read nothing, but keep the timer running for when one comes back on.
        if !activeProviderIDs().isEmpty {
            await coordinator.refresh(nil, intent: .scheduled)
            updateUI(states: currentStates)
        }
        if timerTask != nil {
            scheduleTimer(after: nextTimerDelay())
        }
    }


    public func performScheduledPoll() async {
        await coordinator.refresh(nil, intent: .scheduled)
        updateUI(states: currentStates)
    }

    public func performUserRefresh() async {
        await coordinator.refresh(nil, intent: .userInitiated)
        updateUI(states: currentStates)
    }

    @objc public func togglePopover() {
        guard let button = statusItem?.button, let popover else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            updateUI(states: currentStates)
            Task {
                await performScheduledPoll()
            }
            let screen = button.window?.screen ?? NSScreen.main
            // In headless XCTest the status item's NSStatusBarWindow has frame (0, 0, 16, 0)
            // and conversion yields -11 pt; guard frame.height > 0 so headless runs fall back
            // to screen.visibleFrame.maxY (22 Sep 2026).
            let anchorBottom: CGFloat
            if let window = button.window, window.frame.height > 0 {
                anchorBottom = window.convertToScreen(button.convert(button.bounds, to: nil)).minY
            } else {
                anchorBottom = screen?.visibleFrame.maxY ?? 700
            }
            let visibleMinY = screen?.visibleFrame.minY ?? 0
            let maxPopoverHeight = max(1, Self.popoverMaxHeight(anchorBottom: anchorBottom, visibleMinY: visibleMinY))
            popover.appearance = resolvedAppearance
            if let hosting = popover.contentViewController as? NSHostingController<SingleProviderPopoverView> {
                hosting.rootView = SingleProviderPopoverView(model: self, maxPopoverHeight: maxPopoverHeight)
                popover.contentSize = NSSize(width: 420, height: hosting.view.fittingSize.height)
            } else if let vc = popover.contentViewController {
                popover.contentSize = NSSize(width: 420, height: vc.view.fittingSize.height)
            }
            NSApp?.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            startWatchingOutsideMouseDown()
        }
    }

    @objc private func statusItemClicked() {
        togglePopover()
    }

    /// Sets the icon, its label and its next deadline from `currentStates`, then decides the reset notification, which
    /// writes its records and hands any notification to macOS. It never calls `updateUI`, schedules the poll timer,
    /// reloads a loader or starts a read: `updateUI` re-arms the poll timer, so calling it here could bring a read
    /// forward (Codex plan review A4, 12 Dec 2026).
    private func refreshAttention() {
        let now = clock.now
        let active = activeProviderIDs()
        var corePools: [ProviderID: QuotaPool] = [:]
        for provider in active { corePools[provider] = corePool(for: provider) }
        let shown = MenuBarAttention.evaluate(states: currentStates, active: active, corePools: corePools, now: now)
        attention = shown
        attentionRefreshCount += 1
        // Also the open popover's redraw at a reset, a clock change and a wake: a `@Published` set sends
        // `objectWillChange` even when the value is unchanged, and the popover's body reads the clock afresh. Keep it an
        // unconditional set. The three redraw tests at the end of `MenuBarAttentionStatusItemTests` pin it (14 Dec 2026).
        currentAccessibility = Self.attentionLabel(shown, name: providerDisplayName)

        var badge: IconRenderer.Badge?
        var dimmed = false
        switch shown {
        case .exhausted: badge = .exhausted
        case .low: badge = .low
        case .dimmed: dimmed = true
        case .plain: break
        }
        if let button = statusItem?.button {
            button.image = currentBarImage
            button.imagePosition = .imageOnly
            button.title = ""
            // The bar's own dimming, which matched the template drawn at 35% ink on the real bar and keeps the
            // button clickable (`scratch/icon-attention-2026-12-12/DRAWING-PROBE.md`).
            button.appearsDisabled = dimmed
            button.setAccessibilityLabel(currentAccessibility)
        }
        attentionBadgeView?.image = badge.map(IconRenderer.badgeImage)
        attentionBadgeView?.isHidden = badge == nil

        scheduleAttentionDeadline(
            MenuBarAttention.nextChange(states: currentStates, active: active, corePools: corePools, now: now)
        )
        tellLimits(active: active, corePools: corePools, now: now)
    }

    // MARK: - Reset notification

    /// Decides, writes the records once, then schedules: the order is synchronous, so a second refresh straight after,
    /// as on a wake, finds the records written (plan "The rule", "Order"). Nothing is told or recorded while the switch
    /// is off, while macOS does not allow notifications, or with no `UserDefaults` to keep the records in.
    private func tellLimits(active: [ProviderID], corePools: [ProviderID: QuotaPool], now: Date) {
        guard let poster = limitNotifications, let userDefaults,
              limitNotificationsEnabled, limitNotificationPermission == .allowed else { return }
        let counted = MenuBarAttention.counted(states: currentStates, active: active, corePools: corePools, now: now)
        let records = LimitNotificationSetting.readRecords(userDefaults)
        let decision = LimitNotificationRule.decide(counted: counted, records: records, now: now)
        if decision.records != records {
            LimitNotificationSetting.writeRecords(decision.records, to: userDefaults)
        }
        for entry in decision.tell {
            guard let band = entry.band, let reset = entry.window.resetsAt else { continue }
            let key = LimitNotificationKey(provider: entry.limit.provider, window: entry.window.id, band: band)
            let text = Self.limitNotificationText(entry, name: providerDisplayName, timeZone: limitNotificationTimeZone())
            let window = "\(entry.limit.provider.rawValue)|\(entry.window.id.rawValue)"
            let resetText = ISO8601DateFormatter().string(from: reset)
            let written = decision.records[key]
            // A window told Exhausted also gets a Low record, so a jump to 100% does not tell Low later in the cycle
            // (the rule). When macOS refuses, nothing was shown, so a Low record this decision wrote goes too. A
            // Low record from an earlier, shown notification stays (Codex PR #35 review, 12 Dec 2026).
            let lowKey = LimitNotificationKey(provider: key.provider, window: key.window, band: .low)
            let writtenLow = band == .exhausted && decision.records[lowKey] != records[lowKey] ? decision.records[lowKey] : nil
            // One identifier per tell. A refilled budget keeps its reset time, and macOS replaces a notification that
            // shares an identifier (Codex stage review S2, 12 Dec 2026).
            let identifier = "\(LimitNotificationSetting.entry(key))|\(UUID().uuidString)"
            poster.schedule(identifier: identifier, title: text.title, body: text.body) { [weak self] error in
                guard let self else { return }
                guard let error else {
                    self.diagnostics?.logInfo("[NOTIFY] scheduled window=\(window) band=\(band.rawValue) reset=\(resetText)")
                    return
                }
                let nsError = error as NSError
                let code = "error=\(nsError.domain) \(nsError.code)"
                guard SystemLimitNotifications.isNotAllowed(error) else {
                    // At most once per cycle: a failure is logged and the record stays (Mark's default 6, 12 Dec 2026).
                    self.diagnostics?.logInfo("[NOTIFY] scheduling failed window=\(window) band=\(band.rawValue) \(code)")
                    return
                }
                // The cached permission was stale: notifications were turned off after the last read. Nothing was
                // shown, so the record is released, and only while it is still the one this decision wrote. A later
                // cycle's record stays (Codex stage review S1, 12 Dec 2026).
                let released = self.releaseLimitRecord(key, ifStill: written)
                _ = self.releaseLimitRecord(lowKey, ifStill: writtenLow)
                self.diagnostics?.logInfo(
                    "[NOTIFY] scheduling not allowed window=\(window) band=\(band.rawValue) \(code) record "
                        + (released ? "released" : "not released, a later decision changed or ended it")
                )
                self.refreshLimitNotificationPermission()
            }
        }
    }

    private func releaseLimitRecord(_ key: LimitNotificationKey, ifStill written: LimitNotificationRecord?) -> Bool {
        guard let userDefaults, let written else { return false }
        var records = LimitNotificationSetting.readRecords(userDefaults)
        guard records[key] == written else { return false }
        records[key] = nil
        LimitNotificationSetting.writeRecords(records, to: userDefaults)
        return true
    }

    /// The badge's own limit name and state for the title, and the card's own remaining text with the reset's day for
    /// the body. The card keeps 99.99% used as "<1% left", so the body never contradicts the band. The day is always
    /// named, because the notification stays in Notification Center after today.
    static func limitNotificationText(
        _ entry: MenuBarAttentionWindow,
        name: (ProviderID) -> String,
        timeZone: TimeZone
    ) -> (title: String, body: String) {
        let state = entry.band == .exhausted ? "used up" : "low"
        var body = "\(formatRemainingPercentage(entry.window.used))."
        if let reset = entry.window.resetsAt {
            body += " Resets \(shortDayTime(reset, in: timeZone))."
        }
        return ("\(limitName(entry.limit, name: name)) \(state)", body)
    }

    /// The Settings switch. Published, then written. Turning it on decides at once, and asks macOS if it has not been
    /// asked.
    public func setLimitNotificationsEnabled(_ enabled: Bool) {
        guard enabled != limitNotificationsEnabled else { return }
        limitNotificationsEnabled = enabled
        if let userDefaults { LimitNotificationSetting.setEnabled(enabled, in: userDefaults) }
        guard enabled else { return }
        if limitNotificationPermission == .notAnswered { requestLimitPermission() }
        refreshAttention()
    }

    /// Reads what macOS allows. Runs at launch, after every `updateUI` and when Settings appears. A change to allowed
    /// decides at once.
    public func refreshLimitNotificationPermission() {
        guard let poster = limitNotifications else { return }
        permissionReadsStarted += 1
        let sequence = permissionReadsStarted
        poster.readPermission { [weak self] permission in
            self?.applyLimitPermission(permission, sequence: sequence)
        }
    }

    private func applyLimitPermission(_ permission: LimitNotificationPermission, sequence: Int) {
        guard sequence > permissionReadApplied else { return }
        permissionReadApplied = sequence
        guard permission != limitNotificationPermission else { return }
        limitNotificationPermission = permission
        diagnostics?.logInfo("[NOTIFY] permission \(permission.logText)")
        if permission == .notAnswered, limitNotificationsEnabled, !hasRequestedLimitPermission {
            requestLimitPermission()
        }
        if permission == .allowed { refreshAttention() }
    }

    /// Asks macOS at most once per launch. The answer arrives through a fresh read.
    private func requestLimitPermission() {
        guard let poster = limitNotifications, !hasRequestedLimitPermission else { return }
        hasRequestedLimitPermission = true
        poster.requestPermission { [weak self] result in
            if case .failure(let error) = result {
                let nsError = error as NSError
                self?.diagnostics?.logInfo("[NOTIFY] permission request failed error=\(nsError.domain) \(nsError.code)")
            }
            self?.refreshLimitNotificationPermission()
        }
    }

    /// The render probe has no poster. It sets the answer Settings draws.
    func setLimitNotificationPermissionForProbe(_ permission: LimitNotificationPermission) {
        limitNotificationPermission = permission
    }

    /// The Settings button shown when the permission is refused.
    public func openNotificationSettings() {
        guard let poster = limitNotifications, !poster.openSettings() else { return }
        diagnostics?.logInfo("[NOTIFY] could not open Notification Settings")
    }

    private func scheduleAttentionDeadline(_ deadline: Date?) {
        attentionDeadlineTask?.cancel()
        attentionDeadlineTask = nil
        guard let deadline else { return }
        let clock = self.clock
        let sleeper = self.sleeper
        attentionDeadlineTask = Task { [weak self, clock, sleeper] in
            // The time left is read when the task first runs, not when it was made: a busy main actor would otherwise
            // add its delay to the sleep (Codex stage review C2, 12 Dec 2026). At most a day, as the recovery timer
            // bounds its sleep. The refresh then times the next change again.
            let remaining = min(max(deadline.timeIntervalSince(clock.now), 0), 86_400)
            do {
                try await sleeper.sleep(for: .seconds(remaining))
            } catch {
                // `SystemSleeper` throws only when a newer refresh cancels the task. Another sleeper's failure leaves
                // the icon as it is until the next refresh, which a read, a wake or a clock change brings.
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.refreshAttention()
        }
    }

    /// A wall-clock jump changes which readings count without any time passing (Codex plan review A3, 12 Dec 2026).
    private func startObservingClockChange() {
        let token = appNotificationCenter.addObserver(
            forName: .NSSystemClockDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshAttention()
            }
        }
        clockChangeObserver = WakeObserverBox(center: appNotificationCenter, token: token)
    }

    /// The menu bar item's VoiceOver label. Each limit names its period, because a used-up week and a used-up 5-hour
    /// window recover at very different times (Codex plan re-check N2, 12 Dec 2026).
    nonisolated static func attentionLabel(_ attention: MenuBarAttention, name: (ProviderID) -> String) -> String {
        func list(_ items: [String]) -> String {
            guard items.count > 1 else { return items.first ?? "" }
            return items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
        }
        func limit(_ limit: MenuBarAttentionLimit) -> String { limitName(limit, name: name) }
        switch attention {
        case .plain:
            return "Quota Finch — open usage"
        case .exhausted(let limits):
            return "Quota Finch — \(list(limits.map(limit))) used up — open usage"
        case .low(let limits):
            return "Quota Finch — \(list(limits.map(limit))) low — open usage"
        case .dimmed(let missing):
            return "Quota Finch — no current reading for \(list(missing.map(name))) — open usage"
        }
    }

    /// "Claude 5-hour limit", "Antigravity Claude / GPT models weekly limit": the badge label's and the notification's.
    nonisolated static func limitName(_ limit: MenuBarAttentionLimit, name: (ProviderID) -> String) -> String {
        [name(limit.provider), limit.poolName, limit.period == .session ? "5-hour" : "weekly", "limit"]
            .compactMap { $0 }
            .joined(separator: " ")
    }

    public func updateUI(states incoming: [ProviderID: ProviderState]) {
        // The single place coordinator state enters the model, so the one mask here covers every view and a
        // late observation from before an off stretch. Setting nil keeps `lastSuccess` for Settings.
        var states = incoming
        for (provider, state) in incoming {
            guard let snapshot = state.lastGood else { continue }
            let switching = (pendingSwitches[provider] ?? 0) > 0
            let predatesOn = onSince[provider].map { snapshot.readAt <= $0 } ?? false
            if switching || predatesOn || providerSelection.off.contains(provider) {
                var masked = state
                masked.lastGood = nil
                states[provider] = masked
            }
        }
        self.currentStates = states
        let now = clock.now
        let slots = MenuBarModel.slots(states: states, registry: registry, now: now)
        let headline = MenuBarModel.headline(states: states, registry: registry, now: now)

        var eligibleByProvider: [ProviderID: [UsageWindow]] = [:]
        for (provider, state) in states {
            if let snapshot = state.lastGood {
                let eligible = snapshot.windows.filter {
                    Eligibility.isEligible(window: $0, snapshotReadAt: snapshot.readAt, now: now)
                }
                eligibleByProvider[provider] = CoordinatorStatusItem.orderWindowsForPresentation(eligible, pools: snapshot.pools)
            } else {
                eligibleByProvider[provider] = []
            }
        }

        self.currentEligibleWindows = eligibleByProvider
        self.currentSlots = slots
        self.currentHeadline = headline

        self.currentTitle = ""
        refreshAttention()
        refreshLimitNotificationPermission()

        // Prune transient expansion state:
        // On each successful snapshot, intersect with that snapshot's accepted pool IDs;
        // clear entries for removed providers or when no snapshot is present.
        // We do NOT prune merely because a window expires.
        for provider in Array(expandedPools.keys) {
            guard registry.descriptors[provider] != nil, let state = states[provider] else {
                expandedPools.removeValue(forKey: provider)
                continue
            }
            if let snapshot = state.lastGood {
                let acceptedPools = snapshot.reportedPools
                if let currentExpanded = expandedPools[provider] {
                    expandedPools[provider] = currentExpanded.intersection(acceptedPools)
                }
            } else {
                expandedPools.removeValue(forKey: provider)
            }
        }
        expandedResetTimes = expandedResetTimes.intersection(Set(registry.descriptors.keys))

        if timerTask != nil && !isTicking {
            let delay = nextTimerDelay(at: now)
            if delay < 295 {
                scheduleTimer(after: delay)
            }
        }

        onDidUpdateUI?(states)
        popoverHistory.reload()
        popoverTokens.reload()
        windowHistory.reload()
    }

    private func defaultUnmappedExpandedPools(for provider: ProviderID) -> Set<QuotaPool> {
        guard let snapshot = currentStates[provider]?.lastGood else { return [] }
        return snapshot.reportedPools
    }

    public func corePool(for provider: ProviderID) -> QuotaPool? {
        registry.descriptors[provider]?.presentation.corePool
    }

    public func isPoolExpanded(provider: ProviderID, pool: QuotaPool) -> Bool {
        if corePool(for: provider) == nil {
            return expandedPools[provider]?.contains(pool) ?? true
        }
        return expandedPools[provider]?.contains(pool) ?? false
    }

    public func togglePoolExpanded(provider: ProviderID, pool: QuotaPool) {
        var set = expandedPools[provider] ?? (corePool(for: provider) != nil ? [] : defaultUnmappedExpandedPools(for: provider))
        if set.contains(pool) {
            set.remove(pool)
        } else {
            set.insert(pool)
        }
        expandedPools[provider] = set
    }

    public func isResetTimesExpanded(provider: ProviderID) -> Bool {
        expandedResetTimes.contains(provider)
    }

    public func toggleResetTimesExpanded(provider: ProviderID) {
        if expandedResetTimes.contains(provider) {
            expandedResetTimes.remove(provider)
        } else {
            expandedResetTimes.insert(provider)
        }
    }


    public func eligibleWindows(for provider: ProviderID) -> [UsageWindow] {
        eligibleWindows(for: provider, at: clock.now)
    }

    public func eligibleWindows(for provider: ProviderID, at now: Date) -> [UsageWindow] {
        guard let snapshot = currentStates[provider]?.lastGood else { return [] }
        let eligible = snapshot.windows.filter {
            Eligibility.isEligible(window: $0, snapshotReadAt: snapshot.readAt, now: now)
        }
        return CoordinatorStatusItem.orderWindowsForPresentation(eligible, pools: snapshot.pools)
    }

    public static func orderWindowsForPresentation(
        _ windows: [UsageWindow],
        pools: [QuotaPoolInfo]
    ) -> [UsageWindow] {
        windows.sorted { a, b in
            let poolIndexA = pools.firstIndex(where: { $0.pool == a.pool }) ?? Int.max
            let poolIndexB = pools.firstIndex(where: { $0.pool == b.pool }) ?? Int.max
            if poolIndexA != poolIndexB {
                return poolIndexA < poolIndexB
            }
            if a.pool.rawValue != b.pool.rawValue {
                return a.pool.rawValue < b.pool.rawValue
            }
            let rankA = periodRank(a.period)
            let rankB = periodRank(b.period)
            if rankA != rankB {
                return rankA < rankB
            }
            return a.id.rawValue < b.id.rawValue
        }
    }

    private static func periodRank(_ period: QuotaPeriod) -> Int {
        switch period {
        case .session: return 0
        case .weekly: return 1
        }
    }

    public func popoverProviders(timeZone: TimeZone = .current) -> [PopoverProviderViewModel] {
        let now = clock.now
        let allProviders = activeProviderIDs()

        return allProviders.map { provider in
            let desc = registry.descriptors[provider]
            let displayName = providerDisplayName(provider)
            let state = currentStates[provider] ?? ProviderState()
            let snapshot = state.lastGood
            let pools = snapshot?.pools ?? []
            let eligible = eligibleWindows(for: provider, at: now)
            let showsInactive = desc?.presentation.showsInactiveSessionWhenAbsent ?? true

            // A reading is expired when its read timestamp is in the future or older than
            // the staleness limit (1800s), or when the snapshot reports no limit at all (which
            // has nothing that could be resetting, retaining today's "Reading expired" notice).
            // As Codex identified on 23 Sep 2026, a passed reset is not an expired reading: a fresh
            // snapshot whose core windows have all passed reset must reach makeDisplayRows to
            // display "Resetting…" rather than "Reading expired".
            let isReadingExpired = snapshot.map { CoordinatorStatusItem.isReadingExpired($0, now: now) } ?? false
            let headerAgeText: String?
            if let lastSuccess = state.lastSuccess {
                let ageSec = max(0, now.timeIntervalSince(lastSuccess.at))
                let relAge = CoordinatorStatusItem.formatRelativeAge(ageSec)
                // Lowercase in both branches: mid-sentence, and `abbreviateFreshness` matches only "less than 1m".
                // The "Last successful read" branch kept the capital until 7 Oct 2026, so it never abbreviated.
                let lowerFirst = relAge.prefix(1).lowercased() + relAge.dropFirst()
                // `snapshot == nil`: the numbers were withdrawn after a failure, so "Updated" would claim a current
                // reading while a refresh runs (7 Oct 2026).
                // "Updated", not "Checked": this is when data arrived, and "Checked" read as "tried" (Mark, 10 Oct 2026).
                if snapshot == nil || state.status.isDiagnosticFailure || isReadingExpired || state.status == .idle {
                    headerAgeText = "Last successful read \(lowerFirst)"
                } else {
                    headerAgeText = "Updated \(lowerFirst)"
                }
            } else {
                headerAgeText = nil
            }

            let statusBlock: ProviderStatusBlockViewModel?
            let coreRows: [DisplayRow]
            let coreSessionReported: Bool
            let secondaryList: [PopoverSecondaryPoolViewModel]
            let resetItemList: [ProviderResetItem]
            let returnedEligibleWindows: [UsageWindow]
            // Shown whenever the reading holds a balance, through a failure or an expired reading: the card's age line
            // says when it was true (Mark, 7 Oct 2026). The numbers keep their own staleness rule.
            // A row Mark switched off leaves the card only; Settings' builder above still shows it (12 Nov 2026).
            let hidden = hiddenCardRows[provider] ?? []
            let creditsText: String?
            if !hidden.contains(.credits), case .balance(let raw) = snapshot?.credits {
                creditsText = CoordinatorStatusItem.creditBalanceText(raw)
            } else {
                creditsText = nil
            }
            // Shown through a failed or expired read, because the age line says when it was true (Mark, 7 Oct 2026).
            let freeResetsText = hidden.contains(.freeResets) ? nil
                : CoordinatorStatusItem.freeResetsCardText(snapshot?.freeResets, now: now, timeZone: timeZone)
            let cloudCreditText = hidden.contains(.cloudCredit) ? nil
                : CoordinatorStatusItem.cloudCreditCardText(snapshot?.cloudCredit, now: now, timeZone: timeZone)
            let purchasedCreditText = hidden.contains(.purchasedCredit) ? nil
                : CoordinatorStatusItem.purchasedCreditCardText(snapshot?.purchasedCredit)

            if let failureBlock = CoordinatorStatusItem.failureStatusBlock(
                for: state.status,
                provider: provider,
                displayName: displayName,
                claudeSource: provider == .claude ? loadedClaudeSource : nil,
                now: now
            ) {
                statusBlock = ProviderStatusBlockViewModel(
                    title: failureBlock.title,
                    detail: Self.popoverFailureDetail(failureBlock.detail),
                    hint: failureBlock.hint,
                    isWarning: failureBlock.isWarning
                )
                coreRows = []
                coreSessionReported = false
                secondaryList = []
                resetItemList = []
                returnedEligibleWindows = []
            } else if let readingBlock = CoordinatorStatusItem.readingStateBlock(
                hasSnapshot: snapshot != nil,
                hasEarlierRead: state.lastSuccess != nil,
                isExpired: isReadingExpired,
                isRefreshing: state.status == .refreshing
            ) {
                statusBlock = readingBlock
                coreRows = []
                coreSessionReported = false
                secondaryList = []
                resetItemList = []
                returnedEligibleWindows = []
            } else {
                returnedEligibleWindows = eligible

                    let isMapped = corePool(for: provider) != nil
                    let acceptedWindows = snapshot?.windows ?? []
                    let withheld = snapshot?.withheld ?? []
                    // A stored reading can lack pool names. Every reported pool still gets its rows, under its id.
                    let poolInfos = !pools.isEmpty
                        ? pools
                        : (snapshot?.reportedPools ?? []).sorted { $0.rawValue < $1.rawValue }
                            .map { QuotaPoolInfo(pool: $0, displayName: $0.rawValue) }

                    if isMapped {
                        let corePoolWindows = eligible.filter { $0.pool == corePool(for: provider) }
                        let coreAcceptedWindows = acceptedWindows.filter { $0.pool == corePool(for: provider) }
                        let coreWithheld = withheld.filter { $0.pool == corePool(for: provider) }
                        coreSessionReported = coreAcceptedWindows.contains { $0.period == .session }
                            || coreWithheld.contains { $0.period == .session }

                        let corePoolInfos = poolInfos.filter { $0.pool == corePool(for: provider) }

                        if !coreAcceptedWindows.isEmpty || !coreWithheld.isEmpty {
                            coreRows = CoordinatorStatusItem.makeDisplayRows(
                                windows: corePoolWindows,
                                pools: corePoolInfos,
                                showsInactiveSessionWhenAbsent: showsInactive,
                                acceptedSnapshotWindows: coreAcceptedWindows,
                                withheld: coreWithheld,
                                now: now
                            )
                        } else {
                            coreRows = []
                        }

                        let secondaryPoolInfos = poolInfos.filter { $0.pool != corePool(for: provider) }

                        var secondaries: [PopoverSecondaryPoolViewModel] = []
                        for poolInfo in secondaryPoolInfos {
                            if let secondary = CoordinatorStatusItem.makeSecondaryPool(
                                pool: poolInfo.pool,
                                displayName: CoordinatorStatusItem.sidePoolDisplayName(provider: provider, info: poolInfo),
                                eligible: eligible,
                                accepted: acceptedWindows,
                                withheld: withheld,
                                now: now
                            ) {
                                secondaries.append(secondary)
                            }
                        }
                        secondaryList = secondaries

                    } else {
                        coreRows = []
                        coreSessionReported = false
                        var secondaries: [PopoverSecondaryPoolViewModel] = []
                        for poolInfo in poolInfos {
                            if let secondary = CoordinatorStatusItem.makeSecondaryPool(
                                pool: poolInfo.pool,
                                displayName: poolInfo.displayName,
                                eligible: eligible,
                                accepted: acceptedWindows,
                                withheld: withheld,
                                now: now
                            ) {
                                secondaries.append(secondary)
                            }
                        }
                        secondaryList = secondaries
                    }

                    // When coreRows and eligible are both empty, every window the provider reported has
                    // passed its reset. (A reading that reports no limit never gets here: isReadingExpired
                    // catches it above.) A side pool with only withheld limits has rows of its own.
                    // As Codex identified on 23 Sep 2026 (REVISE finding 2), mapped side-only providers
                    // (such as Antigravity without Gemini) or unmapped providers would otherwise show
                    // an empty body under "Updated 1m ago" with no explanatory text.
                    // We show "Resetting…" and not "Reading expired": the cached reading is fresh, but
                    // its windows have lapsed and we are waiting for the provider to report new limits.
                    // No hint is provided because a manual Refresh does not advance provider-side quota lag.
                    if coreRows.isEmpty && eligible.isEmpty && secondaryList.isEmpty {
                        statusBlock = ProviderStatusBlockViewModel(
                            title: SingleProviderPopoverView.resettingTitle,
                            detail: "Waiting for the provider to report its new limits.",
                            hint: nil,
                            isWarning: false
                        )
                    } else {
                        statusBlock = nil
                    }

                    var resetItems: [ProviderResetItem] = []
                    let orderedWindows = CoordinatorStatusItem.orderWindowsForPresentation(eligible, pools: pools)
                    for win in orderedWindows {
                        let label = CoordinatorStatusItem.rowWindowLabel(for: win, pools: pools)
                        // An untouched window has no reset, so it has no reset row. Its idle row in Details already
                        // says why. Mark chose this on 25 Nov 2026.
                        guard let resetsAt = win.resetsAt else { continue }
                        let exactStr: String
                        let exactDateTime: String
                        let zoneLabel: String
                        switch win.semantics {
                        case .idleRolling:
                            exactDateTime = "Reported boundary while idle: \(CoordinatorStatusItem.formatExactResetDate(resetsAt: resetsAt, timeZone: timeZone, includeZone: false))"
                            zoneLabel = CoordinatorStatusItem.formatResetZoneLabel(resetsAt: resetsAt, timeZone: timeZone)
                            exactStr = "Reported boundary while idle: \(CoordinatorStatusItem.formatExactResetDate(resetsAt: resetsAt, timeZone: timeZone, includeZone: true))"
                        case .fixedBoundary:
                            exactDateTime = CoordinatorStatusItem.formatExactResetDate(resetsAt: resetsAt, timeZone: timeZone, includeZone: false)
                            zoneLabel = CoordinatorStatusItem.formatResetZoneLabel(resetsAt: resetsAt, timeZone: timeZone)
                            exactStr = CoordinatorStatusItem.formatExactResetDate(resetsAt: resetsAt, timeZone: timeZone, includeZone: true)
                        case .unknown:
                            exactDateTime = "Unknown reset"
                            zoneLabel = ""
                            exactStr = "Unknown reset"
                        }
                        resetItems.append(
                            ProviderResetItem(
                                id: win.compositeIdentity,
                                label: label,
                                exactDateString: exactStr,
                                exactDateTimeString: exactDateTime,
                                zoneLabel: zoneLabel
                            )
                        )
                    }
                    resetItemList = resetItems
            }

            let datedItems = resetItemList.filter { !$0.zoneLabel.isEmpty }
            let sharedResetZoneLabel: String?
            if !datedItems.isEmpty, let firstZone = datedItems.first?.zoneLabel, datedItems.allSatisfy({ $0.zoneLabel == firstZone }) {
                sharedResetZoneLabel = firstZone
            } else {
                sharedResetZoneLabel = nil
            }

            return PopoverProviderViewModel(
                provider: provider,
                displayName: displayName,
                // Antigravity's top numbers cover the Gemini pool only, while Claude and GPT models
                // report in their own secondary pool below. The subtitle labels the Gemini numbers, so
                // it hides when there are no Gemini rows (such as secondary-only or unavailable
                // states). Chosen by Mark, 23 Sep 2026.
                subtitle: provider == .antigravity && !coreRows.isEmpty ? "Gemini models" : nil,
                pools: pools,
                headerAgeText: headerAgeText,
                state: state,
                eligibleWindows: returnedEligibleWindows,
                now: now,
                showsInactiveSessionWhenAbsent: showsInactive,
                statusBlock: statusBlock,
                coreWindows: coreRows,
                coreSessionReported: coreSessionReported,
                secondaryPools: secondaryList,
                resetItems: resetItemList,
                sourceDisplayName: snapshot?.sourceDisplayName ?? desc?.sourceDisplayName,
                sharedResetZoneLabel: sharedResetZoneLabel,
                creditsText: creditsText,
                freeResetsText: freeResetsText,
                cloudCreditText: cloudCreditText,
                purchasedCreditText: purchasedCreditText
            )
        }
    }

    public func footerUpdatedText() -> String {
        let now = clock.now
        let hasAnyExpired = registry.pinned.contains { provider in
            guard let state = currentStates[provider],
                  state.lastGood != nil,
                  !state.status.isDiagnosticFailure else { return false }
            return eligibleWindows(for: provider, at: now).isEmpty
        }
        if hasAnyExpired {
            return "reading expired"
        }

        let pinnedSnapshotsWithEligible = registry.pinned.compactMap { provider -> ProviderSnapshot? in
            guard let snapshot = currentStates[provider]?.lastGood,
                  !eligibleWindows(for: provider, at: now).isEmpty else { return nil }
            return snapshot
        }
        if let oldest = pinnedSnapshotsWithEligible.min(by: { $0.readAt < $1.readAt }) {
            let age = Int(max(0, now.timeIntervalSince(oldest.readAt)))
            return "updated \(age / 60)m ago"
        }

        let hasAnyDiagnostic = registry.pinned.contains { provider in
            guard let state = currentStates[provider] else { return false }
            return state.status.isDiagnosticFailure
        }
        if hasAnyDiagnostic {
            return "no current reading"
        }

        return "no reading yet"
    }

    // Mark's decision 21 Sep 2026: explicit 5h duration distinguishes rolling session from calendar week;
    // bare "Session" rejected.
    public static func windowLabel(for period: QuotaPeriod) -> String {
        switch period {
        case .session:
            return "Session · 5h"
        case .weekly:
            return "Week"
        }
    }

    /// The name the card gives a pool outside the provider's core pool. The menu bar icon's label names a limit with
    /// it too, so the label and the card's row agree (icon attention plan, 12 Dec 2026).
    nonisolated public static func sidePoolDisplayName(provider: ProviderID, info: QuotaPoolInfo) -> String {
        if provider == .antigravity && info.pool.rawValue == "3p" {
            return "Claude / GPT models"
        }
        return info.displayName
    }

    public static func rowWindowLabel(period: QuotaPeriod, pool: QuotaPool, pools: [QuotaPoolInfo]) -> String {
        let base = windowLabel(for: period)
        if pools.count > 1, let poolName = pools.first(where: { $0.pool == pool })?.displayName {
            return "\(poolName) · \(base)"
        }
        return base
    }

    public static func rowWindowLabel(for window: UsageWindow, pools: [QuotaPoolInfo]) -> String {
        rowWindowLabel(period: window.period, pool: window.pool, pools: pools)
    }

    public enum DisplayRow: Identifiable, Equatable, Sendable {
        case active(UsageWindow)
        case inactiveSession(pool: QuotaPool)
        case resetting(pool: QuotaPool, period: QuotaPeriod)
        /// A limit the source marked unavailable. It says why in words and shows no number.
        case withheld(WithheldWindow)

        public var id: String {
            switch self {
            case .active(let win):
                return win.compositeIdentity
            case .inactiveSession(let pool):
                return "\(pool.rawValue)/session/inactive"
            case .resetting(let pool, let period):
                return "\(pool.rawValue)/\(period.rawValue)/resetting"
            case .withheld(let limit):
                return "\(limit.compositeIdentity)/withheld"
            }
        }
    }

    public enum CoreSlot: Equatable, Sendable {
        case row(DisplayRow)
        case blank
        case notReported
    }

    /// The anchored window is content + 26 pt (measured 22 Sep 2026,
    /// scratch/presentation-pass5-2026-09-22/probe/popover-threshold.swift) and must fit
    /// between the item's bottom and the visible frame's bottom; 4 pt slack; on the measuring
    /// display this gives 843.5 against a measured limit of 847.5.
    /// Evidence is one display; a second display or hidden Dock changes both inputs and the formula
    /// follows them, but that is untested here.
    public static func popoverMaxHeight(anchorBottom: CGFloat, visibleMinY: CGFloat) -> CGFloat {
        anchorBottom - visibleMinY - 30
    }

    // Session slot with no session row: a provider that never reported a session gets .notReported
    // (Codex's "Not reported"); one whose snapshot did report a session gets .blank, so a window the
    // provider reported is never claimed as unreported (Codex, 22 Sep). Since 23 Sep a reported
    // session past its reset arrives as a .resetting row, so that .blank is now only a fallback.
    // When rows is empty, coreSlots returns two blanks regardless of sessionReported,
    // ensuring an unmapped or secondary-only provider makes no spurious core claims.
    public static func coreSlots(
        rows: [DisplayRow],
        sessionReported: Bool
    ) -> (session: CoreSlot, week: CoreSlot, rest: [DisplayRow]) {
        guard !rows.isEmpty else {
            return (.blank, .blank, [])
        }

        var sessionSlot: CoreSlot? = nil
        var weekSlot: CoreSlot? = nil
        var rest: [DisplayRow] = []

        for row in rows {
            switch row {
            case .active(let win):
                if win.period == .session && sessionSlot == nil {
                    sessionSlot = .row(row)
                } else if win.period == .weekly && weekSlot == nil {
                    weekSlot = .row(row)
                } else {
                    rest.append(row)
                }
            case .inactiveSession:
                if sessionSlot == nil {
                    sessionSlot = .row(row)
                } else {
                    rest.append(row)
                }
            case .resetting(_, let period):
                if period == .session && sessionSlot == nil {
                    sessionSlot = .row(row)
                } else if period == .weekly && weekSlot == nil {
                    weekSlot = .row(row)
                } else {
                    rest.append(row)
                }
            case .withheld(let limit):
                if limit.period == .session && sessionSlot == nil {
                    sessionSlot = .row(row)
                } else if limit.period == .weekly && weekSlot == nil {
                    weekSlot = .row(row)
                } else {
                    rest.append(row)
                }
            }
        }

        let finalSession: CoreSlot
        if let sessionSlot {
            finalSession = sessionSlot
        } else if sessionReported {
            finalSession = .blank
        } else {
            finalSession = .notReported
        }

        let finalWeek = weekSlot ?? .blank

        return (finalSession, finalWeek, rest)
    }

    public struct StatusRowItem: Equatable, Identifiable, Sendable {
        public var id: String { text }
        public let band: UsageColorBand
        public let text: String

        public init(band: UsageColorBand, text: String) {
            self.band = band
            self.text = text
        }
    }

    public static func statusRowItems(rows: [DisplayRow]) -> [StatusRowItem] {
        var items: [StatusRowItem] = []
        for row in rows {
            switch row {
            case .active(let win):
                guard let badge = UsageColorBand.severityBadgeText(for: win.used.used) else { continue }
                let col: String
                switch win.period {
                case .session:
                    col = "Session"
                case .weekly:
                    col = "Week"
                }
                items.append(StatusRowItem(band: UsageColorBand.of(percentage: win.used), text: "\(col) \(badge.lowercased())"))
            case .inactiveSession, .resetting, .withheld:
                continue
            }
        }
        return items
    }

    public static func statusRowItems(session: CoreSlot, week: CoreSlot) -> [StatusRowItem] {
        let rows = [session, week].compactMap { slot -> DisplayRow? in
            if case .row(let r) = slot { return r }
            return nil
        }
        return statusRowItems(rows: rows)
    }

    public static func makeDisplayRows(
        windows: [UsageWindow],
        pools: [QuotaPoolInfo],
        showsInactiveSessionWhenAbsent: Bool = true,
        acceptedSnapshotWindows: [UsageWindow]? = nil,
        withheld: [WithheldWindow] = [],
        now: Date
    ) -> [DisplayRow] {
        let poolList = !pools.isEmpty
            ? pools.map(\.pool)
            : Set(windows.map(\.pool)).union(withheld.map(\.pool)).sorted { $0.rawValue < $1.rawValue }
        var rows: [DisplayRow] = []

        for pool in poolList {
            let poolWindows = windows.filter { $0.pool == pool }
            let acceptedPoolWindows = acceptedSnapshotWindows?.filter { $0.pool == pool }
            let poolWithheld = withheld.filter { $0.pool == pool }
            let poolIsPresent = !(acceptedPoolWindows ?? poolWindows).isEmpty || !poolWithheld.isEmpty
            let withheldRows = { (period: QuotaPeriod) in
                poolWithheld.filter { $0.period == period }.map {
                    CoordinatorStatusItem.withheldRow($0, accepted: acceptedPoolWindows ?? poolWindows, now: now)
                }
            }
            // Kept out of `hadSessionInSnapshot`: that branch would add a second row, a false "Resetting…", because
            // `allSatisfy` is true of an empty list.
            let withheldSessionRows = withheldRows(.session)

            let acceptedSessionWindows = acceptedPoolWindows?.filter { $0.period == .session } ?? []
            let hadSessionInSnapshot = !acceptedSessionWindows.isEmpty
            let hasEligibleSession = poolWindows.contains { $0.period == .session }

            if poolIsPresent && !hasEligibleSession && showsInactiveSessionWhenAbsent && !hadSessionInSnapshot
                && withheldSessionRows.isEmpty {
                rows.append(.inactiveSession(pool: pool))
            } else if hadSessionInSnapshot && !hasEligibleSession && acceptedSessionWindows.allSatisfy({ CoordinatorStatusItem.hasPassedReset($0, now: now) }) {
                // On 23 Sep 2026, Antigravity session window reset but provider language server
                // lagged in returning the new window. Showing blank looked like a failure and prompted
                // unnecessary user refreshes. "Resetting…" is displayed only when the reset has actually
                // passed (resetsAt <= now). It is not "No active session" because the snapshot did have a session.
                rows.append(.resetting(pool: pool, period: .session))
            }

            rows += withheldSessionRows
            for win in poolWindows {
                rows.append(.active(win))
            }
            rows += withheldRows(.weekly)

            let acceptedWeeklyWindows = acceptedPoolWindows?.filter { $0.period == .weekly } ?? []
            let hadWeeklyInSnapshot = !acceptedWeeklyWindows.isEmpty
            let hasEligibleWeekly = poolWindows.contains { $0.period == .weekly }

            if hadWeeklyInSnapshot && !hasEligibleWeekly && acceptedWeeklyWindows.allSatisfy({ CoordinatorStatusItem.hasPassedReset($0, now: now) }) {
                // Same rationale as session above: past-reset weekly window shows "Resetting…" rather than blank.
                rows.append(.resetting(pool: pool, period: .weekly))
            }
        }

        return rows
    }

    /// The row for a withheld limit. "Weekly limit reached" is out of date once that week has reset, so the row then waits
    /// for the next reading, as the weekly row beside it does. `accepted` is what the reading reported: the eligible
    /// windows no longer hold a week past its reset.
    private static func withheldRow(_ limit: WithheldWindow, accepted: [UsageWindow], now: Date) -> DisplayRow {
        limit.isOutdated(byResetIn: accepted, at: now) ? .resetting(pool: limit.pool, period: limit.period) : .withheld(limit)
    }

    /// A side pool's section, or nil when the reading has nothing to show in it. A window past its reset has no row here,
    /// unlike in the core pool.
    private static func makeSecondaryPool(
        pool: QuotaPool,
        displayName: String,
        eligible: [UsageWindow],
        accepted: [UsageWindow],
        withheld: [WithheldWindow],
        now: Date
    ) -> PopoverSecondaryPoolViewModel? {
        let windows = eligible.filter { $0.pool == pool }
        let poolWithheld = withheld.filter { $0.pool == pool }
        guard !windows.isEmpty || !poolWithheld.isEmpty else { return nil }

        let rows = [QuotaPeriod.session, .weekly].flatMap { period -> [DisplayRow] in
            windows.filter { $0.period == period }.map { .active($0) }
                + poolWithheld.filter { $0.period == period }.map { withheldRow($0, accepted: accepted, now: now) }
        }
        let highestUsed = windows.map(\.used.used).max() ?? 0
        let band = UsageColorBand.of(percentage: highestUsed)
        return PopoverSecondaryPoolViewModel(
            pool: pool,
            displayName: displayName,
            windows: windows,
            rows: rows,
            collapsedBadge: UsageColorBand.severityBadgeText(for: highestUsed),
            collapsedBand: band == .normal ? nil : band
        )
    }

    /// Settings and the card both ask this, so they cannot disagree. A reading that reports no limit has nothing to show.
    /// One whose limits are all withheld still says why.
    static func isReadingExpired(_ snapshot: ProviderSnapshot, now: Date) -> Bool {
        !Eligibility.isSnapshotCurrent(readAt: snapshot.readAt, now: now) || snapshot.reportedPools.isEmpty
    }

    /// An untouched window has no reset, so it has not passed one.
    private static func hasPassedReset(_ window: UsageWindow, now: Date) -> Bool {
        window.resetsAt.map { $0 <= now } ?? false
    }

    public static func formatReset(
        window: UsageWindow,
        now: Date,
        calendar: Calendar = .current,
        timeZone: TimeZone = .current
    ) -> String? {
        switch window.semantics {
        case .idleRolling:
            return "No usage reported; window rolls while idle"
        case .fixedBoundary:
            // The decoder builds no fixed-boundary window without a reset, so this guard is defensive only.
            guard let resetsAt = window.resetsAt else { return nil }
            return formatReset(resetsAt: resetsAt, now: now, calendar: calendar, timeZone: timeZone)
        case .unknown:
            return nil
        }
    }

    public static func formatConciseReset(
        window: UsageWindow,
        now: Date
    ) -> String? {
        switch window.semantics {
        case .idleRolling:
            return "No usage reported; window rolls while idle"
        case .unknown:
            return nil
        case .fixedBoundary:
            guard let resetsAt = window.resetsAt else { return nil }
            let minutes = max(0, Int(resetsAt.timeIntervalSince(now) / 60))
            if minutes < 1 { return "Resets in less than 1m" }
            if minutes >= 1440 {
                let days = minutes / 1440
                return days == 1 ? "Resets in 1 day" : "Resets in \(days) days"
            }
            if minutes >= 60 { return "Resets in \(minutes / 60)h \(minutes % 60)m" }
            return "Resets in \(minutes)m"
        }
    }

    // The countdown returned to the row on 22 September 2026 at Mark's request;
    // the clock now serves the hover tooltip and Details.
    // Windows without fixed boundaries (.idleRolling, .unknown) return nil so no clock is invented.
    // Windows 7+ days out (or negative) include the date ("d MMM HH:mm") to avoid ambiguous
    // weekday-only reading for a freshly reset weekly window (Codex P1); weekday and comma are
    // omitted to avoid two-line wrapping in half-width cells (seen in field_notes_low_and_exhausted-*-pass2.png).
    public static func formatResetClock(
        window: UsageWindow,
        now: Date,
        calendar: Calendar = .current,
        timeZone: TimeZone = .current
    ) -> String? {
        guard case .fixedBoundary = window.semantics, let resetsAt = window.resetsAt else { return nil }
        var cal = calendar
        cal.timeZone = timeZone
        let startOfNow = cal.startOfDay(for: now)
        let startOfReset = cal.startOfDay(for: resetsAt)
        guard let dayDistance = cal.dateComponents([.day], from: startOfNow, to: startOfReset).day else {
            return nil
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.calendar = cal

        if dayDistance == 0 {
            formatter.dateFormat = "HH:mm"
        } else if dayDistance >= 1 && dayDistance <= 6 {
            formatter.dateFormat = "EEE HH:mm"
        } else {
            formatter.dateFormat = "d MMM HH:mm"
        }
        return "Resets \(formatter.string(from: resetsAt))"
    }

    /// The reset line under a bar and its hover text. Under a day away the line counts down ("Resets in 4h 7m") and
    /// hover gives the clock. A day or more away the line gives the day and time ("Resets Wed 14:16"), because "Resets
    /// in 3 days" drops up to 23 hours, and hover gives the countdown. Mark chose this on 10 Oct 2026 from a render;
    /// the countdown had been the whole row since 22 Sep. Windows without a fixed boundary keep their own text.
    public static func resetLine(
        window: UsageWindow,
        now: Date,
        calendar: Calendar = .current,
        timeZone: TimeZone = .current
    ) -> (text: String, help: String?)? {
        guard let countdown = formatConciseReset(window: window, now: now) else { return nil }
        let clock = formatResetClock(window: window, now: now, calendar: calendar, timeZone: timeZone)
        if let clock, let resetsAt = window.resetsAt, resetsAt.timeIntervalSince(now) >= 86_400 {
            return (clock, countdown)
        }
        return (countdown, clock)
    }

    /// Where the pace tick sits on a bar: the share of the window's time still to run, from the left, so it lines up
    /// with the fill, which shows quota left. Fill past the tick means more quota left than time. nil draws no tick.
    /// No clamp: a time left longer than the window (the Mac's clock behind the source's) or a reset already passed
    /// gives nil, not a tick pinned to an end. Only a fixed boundary counts down, and only a known length places it.
    /// `isFinite`: an infinite length would give 0 and a tick at the far left. Plan:
    /// docs/superpowers/plans/2026-12-14-pace-tick-and-codex-untouched.md, D4.
    nonisolated public static func paceTimeLeftFraction(window: UsageWindow, now: Date) -> Double? {
        // No `length > 0` guard: `0 < left <= length` below already needs it.
        guard window.semantics == .fixedBoundary,
              let length = window.length,
              length.isFinite,
              // A fixed-boundary window always has a reset (`UsageWindow`'s invariant), so this unwrap is no guard.
              let resetsAt = window.resetsAt else { return nil }
        let left = resetsAt.timeIntervalSince(now)
        guard left > 0,
              left <= length else { return nil }
        return left / length
    }

    /// The pace tick's words, for VoiceOver and the bar's tooltip: "47% of the window's time left". Rounded down
    /// like the quota percentages, with the same error bound, so 0.29 says 29 and not 28 (0.29 * 100 is
    /// 28.999999999999996). Not `formatRemainingPercentage`: its "more than" marks the quota colour bands, which mean
    /// nothing for time (Neon, plan review F2). Under 1% says "less than 1%", so minutes left never read as 0%. Below
    /// the whole window says 99% at most, so 100% means exactly the full window (D8): the error bound alone lifts a
    /// fraction within two ulps of 1 to 100 (Neon, stage review S6).
    nonisolated public static func formatPaceTimeLeft(_ fraction: Double) -> String {
        let arithmeticErrorBound = 2 * (100.0).ulp
        let shown = min((fraction * 100 + arithmeticErrorBound).rounded(.down), fraction < 1 ? 99 : 100)
        let number = shown < 1 ? "less than 1%" : "\(Int(shown))%"
        return "\(number) of the window's time left"
    }

    // Mark's decision 21 Sep 2026: quota left rather than used throughout;
    // mirrors CodexBar footer ("N% left"). The '>' prefix prevents a rounded value
    // (e.g. 59.99% used -> 40% remaining) from claiming a severity band (.warning at 60% used)
    // that the true value has not reached.
    // Whole numbers rounded down since 10 Oct 2026 (Fable's review), so a label does not claim more than is left.
    // The floor first adds `arithmeticErrorBound`, because 41% left arrives as 40.99999999999999 from a remaining
    // fraction and a plain floor showed the wrong whole number for 7 of the 101 values k/100. Converting a fraction
    // rounds three times (1 - f, times 100, 100 - used), adding at most 1.98e-14 points; 2 ulp(100) covers that.
    // The cost: a value less than 5.6e-14 points below a whole number (the bound, that error and the addition's own
    // rounding) shows that whole number. Wider margins (a 6-place snap, then 1e-9) rounded genuine values up, such as
    // 0.9999999995% left showing "1%" (Sol, 10 Oct 2026). Derivation and measurement:
    // scratch/popover-whole-percent-2026-10-10/ (METHOD-QUESTION-sol.md, METHOD-ANSWER-sol.md, noise-bound.py).
    nonisolated static func formatRemainingPercentage(_ percentage: Percentage) -> String {
        let arithmeticErrorBound = 2 * (100.0).ulp
        let used = percentage.used
        let remaining = 100.0 - used
        let shown = (remaining + arithmeticErrorBound).rounded(.down)
        let formattedShown = String(Int(shown))
        if used > 0 && shown == 100.0 {
            return "<100% left"
        }
        if remaining > 0 && shown == 0.0 {
            return "<1% left"
        }
        if shown < remaining && UsageColorBand.severityBadgeText(for: 100.0 - shown) != UsageColorBand.severityBadgeText(for: used) {
            return ">\(formattedShown)% left"
        }
        return "\(formattedShown)% left"
    }

    public static func remainingParts(_ p: Percentage) -> (number: String, suffix: String) {
        let formatted = formatRemainingPercentage(p)
        if let lastSpace = formatted.lastIndex(of: " ") {
            let number = String(formatted[..<lastSpace])
            let suffix = String(formatted[formatted.index(after: lastSpace)...])
            return (number, suffix)
        }
        return (formatted, "")
    }

    public static func formatRelativeAge(_ seconds: TimeInterval) -> String {
        let intSecs = Int(max(0, seconds))
        if intSecs < 60 {
            return "Less than 1m ago"
        } else {
            return "\(intSecs / 60)m ago"
        }
    }

    // One label for each account item, used by the card's rows and by Settings, so the two name each item the same way.
    public static let creditsLabel = "Credits"
    public static let freeResetsLabel = "Free resets"
    public static let cloudCreditLabel = "Cloud credit"
    public static let purchasedCreditLabel = "Usage credits"

    /// Formats a decimal balance string for display, rounding whole credits up to match the Codex app
    /// (found 7 Oct 2026; for example, "514.4048152500" shows as 515). Uses `Decimal`, never `Double`, so the
    /// wire format string remains exact without floating-point representation drift.
    public static func creditBalanceText(_ raw: String, locale: Locale = .current) -> String? {
        guard var decimal = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")) else {
            return nil
        }
        var rounded = Decimal()
        NSDecimalRound(&rounded, &decimal, 0, .up)
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = locale
        formatter.maximumFractionDigits = 0
        formatter.usesGroupingSeparator = true
        return formatter.string(from: rounded as NSDecimalNumber) ?? "\(rounded)"
    }

    // Visually abbreviates freshness ("less than 1m" -> "<1m") to conserve row width in popover display.
    // Visual only: the Text view carries the original unabbreviated string as its accessibilityLabel
    // so VoiceOver announces the spoken phrase ("less than") rather than punctuation symbols.
    public static func abbreviateFreshness(_ text: String) -> String {
        text.replacingOccurrences(of: "less than 1m", with: "<1m")
    }

    /// The card's reset formatters, one per pattern, kept like `shortTimeFormatter` (`:63-91`). Before 14 Dec 2026
    /// each call built its own, and the card calls these three times per window on every read and every open.
    /// That cost 3.7 ms per `popoverProviders()` on three providers, 96% of it a new formatter loading ICU's date
    /// symbols (`scratch/closed-popover-redraw-2026-12-14/FINDINGS.md`, fourth round). Reused, it is 0.046 ms.
    /// The zone and calendar are set on every call, as `shortTime` sets its zone. A cache keyed by zone was as fast
    /// but could keep an old zone, and it grows with each zone.
    private static var resetFormatters: [String: DateFormatter] = [:]

    private static func resetFormatter(_ pattern: String, calendar: Calendar, timeZone: TimeZone) -> DateFormatter {
        let formatter: DateFormatter
        if let cached = resetFormatters[pattern] {
            formatter = cached
        } else {
            formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = pattern
            resetFormatters[pattern] = formatter
        }
        formatter.timeZone = timeZone
        var cal = calendar
        cal.timeZone = timeZone
        formatter.calendar = cal
        return formatter
    }

    public static func formatExactResetDate(
        resetsAt: Date,
        calendar: Calendar = .current,
        timeZone: TimeZone = .current,
        includeZone: Bool = true
    ) -> String {
        let pattern = includeZone ? "d MMM yyyy, HH:mm zzz" : "d MMM yyyy, HH:mm"
        return resetFormatter(pattern, calendar: calendar, timeZone: timeZone).string(from: resetsAt)
    }

    public static func liveFreeResetExpiries(_ resets: FreeResets?, now: Date) -> [Date] {
        guard let resets else { return [] }
        switch resets {
        case .available(let expiries):
            return expiries.filter { $0 > now }.sorted()
        case .unreadable:
            return []
        }
    }

    public static func freeResetsCardText(_ resets: FreeResets?, now: Date, timeZone: TimeZone = .current) -> String? {
        guard let resets else { return nil }
        switch resets {
        case .unreadable:
            return nil
        case .available:
            let live = liveFreeResetExpiries(resets, now: now)
            guard !live.isEmpty else { return nil }

            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = "d MMM"

            if live.count == 1 {
                return "1, expires \(formatter.string(from: live[0]))"
            } else {
                return "\(live.count), next expires \(formatter.string(from: live[0]))"
            }
        }
    }

    public static func freeResetsSettingsText(_ resets: FreeResets?, now: Date, timeZone: TimeZone = .current) -> String? {
        guard let resets else { return nil }
        switch resets {
        case .unreadable(let detail):
            return "Couldn't read: \(detail)"
        case .available:
            let live = liveFreeResetExpiries(resets, now: now)
            guard !live.isEmpty else { return "None" }

            if live.count == 1 {
                let dateStr = formatExactResetDate(resetsAt: live[0], timeZone: timeZone)
                return "1, expires \(dateStr)"
            } else {
                let lines = live.map { formatExactResetDate(resetsAt: $0, timeZone: timeZone) }
                return "\(live.count), expiring:\n" + lines.joined(separator: "\n")
            }
        }
    }

    public static func cloudCreditCardText(_ credit: CloudCredit?, now: Date, timeZone: TimeZone = .current) -> String? {
        guard let credit else { return nil }
        switch credit {
        case .notGranted:
            return nil
        case .granted(_, let remaining, let expiresAt, let locked):
            guard expiresAt > now else { return nil }
            if locked {
                return "Locked"
            }
            // A spent credit leaves the card (Mark, 22 Oct 2026). From 18 Oct his card read "$0, expires 5 Nov", a row
            // with nothing to use until the credit expired. Spent means under a cent, the amount Settings prints as
            // "$0.00", so the card drops the row exactly when Settings says $0.00. Settings keeps the row. A locked
            // credit still says "Locked" above, whatever its balance, because that is a state Mark can act on.
            guard remaining >= smallestPrintedDollarAmount else { return nil }
            guard let remStr = formatDollarAmount(remaining, scale: 0) else {
                return nil
            }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = "d MMM"
            return "\(remStr), expires \(formatter.string(from: expiresAt))"
        }
    }

    public static func purchasedCreditCardText(_ credit: PurchasedCredit?) -> String? {
        guard let credit else { return nil }
        switch credit {
        case .balance(let minorUnits, let exponent, let currency):
            guard let amountStr = formatMoney(minorUnits: minorUnits, exponent: exponent, currency: currency) else {
                return nil
            }
            return amountStr
        case .unreadable:
            return nil
        }
    }

    public static func purchasedCreditSettingsText(_ credit: PurchasedCredit?) -> String? {
        guard let credit else { return nil }
        switch credit {
        case .balance(let minorUnits, let exponent, let currency):
            return formatMoney(minorUnits: minorUnits, exponent: exponent, currency: currency)
        case .unreadable(let detail):
            return "Couldn't read: \(detail)"
        }
    }

    public static func monthlySpendSettingsText(_ spend: MonthlySpend?) -> String? {
        guard let spend else { return nil }
        switch spend {
        case .off:
            return "Off"
        case .on(let used, let limit, let decimalPlaces, let currency):
            guard let usedStr = formatMoney(minorUnits: used, exponent: decimalPlaces, currency: currency),
                  let limitStr = formatMoney(minorUnits: limit, exponent: decimalPlaces, currency: currency) else {
                return nil
            }
            return "\(usedStr) of \(limitStr) this month"
        }
    }

    public static func formatMoney(minorUnits: Int, exponent: Int, currency: String) -> String? {
        let divisor = pow(Decimal(10), exponent)
        let amount = Decimal(minorUnits) / divisor
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .currency
        formatter.currencyCode = currency
        formatter.minimumFractionDigits = exponent
        formatter.maximumFractionDigits = exponent
        return formatter.string(from: amount as NSDecimalNumber)
    }

    public static func cloudCreditSettingsText(_ credit: CloudCredit?, now: Date, timeZone: TimeZone = .current) -> String? {
        guard let credit else { return nil }
        switch credit {
        case .notGranted:
            return "None"
        case .granted(let limit, let remaining, let expiresAt, let locked):
            guard expiresAt > now else { return "None" }
            if locked {
                return "Locked"
            }
            guard let remStr = formatDollarAmount(remaining, scale: 2),
                  let limStr = formatDollarAmount(limit, scale: 2) else {
                return nil
            }
            let dateStr = formatExactResetDate(resetsAt: expiresAt, timeZone: timeZone)
            return "\(remStr) of \(limStr), expires \(dateStr)"
        }
    }

    /// Below this, `formatDollarAmount` prints "$0" or "$0.00", and the card treats a cloud credit as spent.
    private static let smallestPrintedDollarAmount = 0.01

    private static func formatDollarAmount(_ value: Double, scale: Int) -> String? {
        // Values below 0.01 floor to zero; handling them here avoids scientific notation
        // strings from small Double values (e.g. 5e-324) and keeps the subsequent Decimal conversion
        // inside the 0.01...1,000,000 range where Decimal(string:) and NSDecimalRound cannot fail.
        if value < smallestPrintedDollarAmount {
            return scale == 0 ? "$0" : "$0.00"
        }
        guard var decimal = Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX")) else {
            return nil
        }
        var rounded = Decimal()
        NSDecimalRound(&rounded, &decimal, scale, .down)
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.minimumFractionDigits = scale
        formatter.maximumFractionDigits = scale
        guard let formattedNumber = formatter.string(from: rounded as NSDecimalNumber) else {
            return nil
        }
        return "$\(formattedNumber)"
    }

    public static func formatResetZoneLabel(
        resetsAt: Date,
        calendar: Calendar = .current,
        timeZone: TimeZone = .current
    ) -> String {
        resetFormatter("zzz", calendar: calendar, timeZone: timeZone).string(from: resetsAt)
    }

    public static func formatReset(
        resetsAt: Date,
        now: Date,
        calendar: Calendar = .current,
        timeZone: TimeZone = .current
    ) -> String {
        var cal = calendar
        cal.timeZone = timeZone

        if cal.isDate(resetsAt, inSameDayAs: now) {
            let timeFormatter = DateFormatter()
            timeFormatter.locale = Locale(identifier: "en_US_POSIX")
            timeFormatter.timeZone = timeZone
            timeFormatter.dateFormat = "HH:mm"
            let timeStr = timeFormatter.string(from: resetsAt)

            let diff = max(0, Int(resetsAt.timeIntervalSince(now)))
            let hours = diff / 3600
            let mins = (diff / 60) % 60

            let countdownStr: String
            if hours > 0 {
                if mins > 0 {
                    countdownStr = "in \(hours)h \(mins)m"
                } else {
                    countdownStr = "in \(hours)h"
                }
            } else {
                countdownStr = "in \(mins)m"
            }

            return "resets \(timeStr) · \(countdownStr)"
        } else {
            let dateFormatter = DateFormatter()
            dateFormatter.locale = Locale(identifier: "en_US_POSIX")
            dateFormatter.timeZone = timeZone
            dateFormatter.dateFormat = "EEE d MMM, HH:mm"
            let dateStr = dateFormatter.string(from: resetsAt)
            return "resets \(dateStr)"
        }
    }

    public static func unavailabilityHint(provider: ProviderID, reason: Unavailability, displayName: String? = nil, claudeSource: ClaudeSource? = nil) -> String {
        let name = displayName ?? provider.rawValue.capitalized
        switch reason {
        case .credentialMissing:
            if provider == .claude, claudeSource == .desktop {
                return "Open Claude Desktop and sign in. Then refresh."
            }
            if provider == .claude {
                return "Check the Claude Code login keychain entry. Then refresh."
            }
            return "Check your \(name) credentials. Then refresh."
        case .credentialUnreadable:
            // Deliberately vaguer than `.credentialMissing`, because we genuinely do not know which
            // it is. Sending the user to re-add a credential that is actually present would waste
            // their time on the wrong repair.
            return "Refresh. Quota Finch could not read the \(name) credentials. Sign in again only if it keeps happening."
        case .providerNotRunning:
            if provider == .antigravity {
                return "Start Antigravity, or install the agy CLI."
            }
            return "Check that \(name) is running. Then refresh."
        case .endpointNotFound:
            return "Refresh. The endpoint was not found."
        case .authorizationNeededNotAsked:
            if provider == .claude, claudeSource == .desktop {
                return "Use Set up Claude Desktop in Settings → Providers → Claude. Keychain access for Claude Desktop is not authorised."
            }
            return "Refresh. Keychain access is not authorised."
        case .providerBinaryMissing:
            if provider == .claude, claudeSource == .desktop {
                return "Reinstall Quota Finch. The Claude Desktop helper is missing from this build."
            }
            if provider == .claude {
                return "Check that /usr/bin/security is installed on macOS."
            }
            return "Install agy, or start Antigravity."
        case .providerSpawnFailed(_):
            if provider == .claude, claudeSource == .desktop {
                return "Refresh. Quota Finch could not start the Claude Desktop helper."
            }
            if provider == .claude {
                return "Refresh, or check system resources. Quota Finch could not start the helper."
            }
            return "Check that agy runs from a terminal."
        case .providerNotReady:
            return "Refresh."
        case .authorizationDeclined:
            return "Refresh. Keychain access was denied."
        }
    }

    public static var unavailabilityNoticeTint: Color {
        .orange
    }

    public static func unavailabilityNoticeTitle(_ reason: Unavailability, claudeSource: ClaudeSource? = nil) -> String {
        switch reason {
        case .credentialMissing:
            return "Credentials unavailable"
        case .credentialUnreadable:
            return "Credentials unreadable"
        case .providerNotRunning:
            return "Not running"
        case .endpointNotFound:
            return "Endpoint not found"
        case .authorizationNeededNotAsked:
            return "Authorisation needed"
        case .providerBinaryMissing:
            if claudeSource == .desktop {
                return "Helper not found"
            }
            return "CLI not found"
        case .providerSpawnFailed(_):
            return couldNotStartTitle
        case .providerNotReady:
            return "Not ready"
        case .authorizationDeclined:
            return "Access denied"
        }
    }

    public static func unavailabilityDetail(_ reason: Unavailability, provider: ProviderID? = nil, claudeSource: ClaudeSource? = nil) -> String {
        switch reason {
        case .credentialMissing:
            if provider == .claude, claudeSource == .desktop {
                return "Claude Desktop credential not found"
            }
            return "Credential missing in login keychain"
        case .credentialUnreadable:
            if provider == .claude, claudeSource == .desktop {
                return "Could not read or validate Claude Desktop credentials"
            }
            return "Credential absent, or the keychain search failed"
        case .providerNotRunning:
            if provider == .antigravity {
                return "No Antigravity source is running"
            }
            return "Provider is not running"
        case .endpointNotFound:
            return "Endpoint not found"
        case .authorizationNeededNotAsked:
            return "Authorisation needed, not asked"
        case .providerBinaryMissing:
            if provider == .claude, claudeSource == .desktop {
                return "Claude Desktop helper not found in the app bundle"
            }
            if provider == .claude {
                return "/usr/bin/security not found"
            }
            return "agy CLI not found"
        case .providerSpawnFailed(let detail):
            let base: String
            if provider == .claude, claudeSource == .desktop {
                base = "Could not start the Claude Desktop helper"
            } else {
                base = (provider == .claude) ? "Could not run /usr/bin/security" : "Could not start the agy CLI"
            }
            if detail.isEmpty {
                return base
            }
            return "\(base) (\(detail))"
        case .providerNotReady:
            if provider == .claude {
                return "Helper did not become ready in time"
            }
            return "agy did not become ready in time"
        case .authorizationDeclined:
            return "Keychain access was denied"
        }
    }

    // MARK: - Capacity Line (23 Sep 2026)

    // One category per badge level, so the header uses the words of the badges under the deciding bars. A single
    // "constrained" covered both "Getting low" and "Low" until 10 Oct 2026 (Fable's review). A side pool's badge can
    // still say more than the header when main bars decide: that precedence is deliberate (23 Sep 2026).
    public enum CapacityCategory: String, Sendable, Equatable {
        case available
        case gettingLow
        case low
        case exhausted
        case noReading
    }

    // Decides the capacity category for one provider view model according to Mark's rule
    // (main first, side as fallback; active rows decide, side pools fallback, inactive session
    // placeholder never decides). Added 23 Sep 2026.
    public static func capacityCategory(for provider: PopoverProviderViewModel) -> CapacityCategory {
        let activeCoreWindows: [UsageWindow] = provider.coreWindows.compactMap { row in
            switch row {
            case .active(let win):
                return win
            case .inactiveSession, .resetting, .withheld:
                return nil
            }
        }

        // The side pool stands in when the core pool has no row to decide. A withheld core limit is a row, and it says the
        // number is not known, so a healthy side pool must not turn it into "available".
        let hasWithheldCoreLimit = provider.coreWindows.contains { row in
            if case .withheld = row { return true }
            return false
        }

        let decidingWindows: [UsageWindow]
        if !activeCoreWindows.isEmpty {
            decidingWindows = activeCoreWindows
        } else if hasWithheldCoreLimit {
            return .noReading
        } else {
            decidingWindows = provider.secondaryPools.flatMap(\.windows)
        }

        guard !decidingWindows.isEmpty else {
            return .noReading
        }

        if decidingWindows.contains(where: { UsageColorBand.isExhausted($0.used.used) }) {
            return .exhausted
        } else if decidingWindows.contains(where: { UsageColorBand.of(percentage: $0.used.used) == .danger }) {
            return .low
        } else if decidingWindows.contains(where: { UsageColorBand.of(percentage: $0.used.used) == .warning }) {
            return .gettingLow
        } else {
            return .available
        }
    }

    public static func capacitySummary(for providers: [PopoverProviderViewModel]) -> String {
        guard !providers.isEmpty else { return "" }
        let parts = capacityParts(for: providers)
        return parts.joined(separator: " · ")
    }

    // Commas give natural VoiceOver pauses instead of middots.
    public static func capacityAccessibilityLabel(for providers: [PopoverProviderViewModel]) -> String {
        guard !providers.isEmpty else { return "" }
        let parts = capacityParts(for: providers)
        guard !parts.isEmpty else { return "" }
        return "Capacity: " + parts.joined(separator: ", ")
    }

    private static func capacityParts(for providers: [PopoverProviderViewModel]) -> [String] {
        var availableCount = 0
        var gettingLowCount = 0
        var lowCount = 0
        var exhaustedCount = 0
        var noReadingCount = 0

        for provider in providers {
            switch capacityCategory(for: provider) {
            case .available:
                availableCount += 1
            case .gettingLow:
                gettingLowCount += 1
            case .low:
                lowCount += 1
            case .exhausted:
                exhaustedCount += 1
            case .noReading:
                noReadingCount += 1
            }
        }

        var parts: [String] = []
        if availableCount > 0 {
            parts.append("\(availableCount) available")
        }
        if gettingLowCount > 0 {
            parts.append("\(gettingLowCount) getting low")
        }
        if lowCount > 0 {
            parts.append("\(lowCount) low")
        }
        if exhaustedCount > 0 {
            parts.append("\(exhaustedCount) exhausted")
        }
        // "Unknown": these providers have no current number to decide by, for any reason (a first read still running, a
        // failed or rejected read, a reading past its 30-minute life, windows just past reset, main limits withheld). "Not reporting" was
        // false for several of those, and "no reading" read as mechanical (Mark and Sol, 10 Oct 2026).
        if noReadingCount > 0 {
            parts.append("\(noReadingCount) unknown")
        }
        return parts
    }
}

public struct PopoverSecondaryPoolViewModel: Identifiable, Equatable, Sendable {
    public var id: String { pool.rawValue }
    public let pool: QuotaPool
    public let displayName: String
    /// The windows with a number. The badge and the folded value come from these.
    public let windows: [UsageWindow]
    /// What the open section draws: the windows above, and any limit the source withheld.
    public let rows: [CoordinatorStatusItem.DisplayRow]
    public let collapsedBadge: String?
    public let collapsedBand: UsageColorBand?

    public init(
        pool: QuotaPool,
        displayName: String,
        windows: [UsageWindow],
        rows: [CoordinatorStatusItem.DisplayRow]? = nil,
        collapsedBadge: String? = nil,
        collapsedBand: UsageColorBand? = nil
    ) {
        self.pool = pool
        self.displayName = displayName
        self.windows = windows
        self.rows = rows ?? windows.map { .active($0) }
        self.collapsedBadge = collapsedBadge
        self.collapsedBand = collapsedBand
    }

    /// A folded row's number: the least left among the pool's eligible windows, the same window `collapsedBadge` comes
    /// from. A bare pool name ("Fable") did not say what the row held (Fable's review; Mark chose the number from a
    /// render, 10 Oct 2026).
    public var collapsedValueText: String? {
        windows.max(by: { $0.used.used < $1.used.used }).map { CoordinatorStatusItem.formatRemainingPercentage($0.used) }
    }

    /// The folded row's visible title: "Fable · 87% left".
    public var collapsedTitle: String {
        collapsedValueText.map { "\(displayName) · \($0)" } ?? displayName
    }
}

public struct ProviderStatusBlockViewModel: Equatable, Sendable {
    public let title: String
    public let detail: String
    public let hint: String?
    public let isWarning: Bool

    public init(title: String, detail: String, hint: String? = nil, isWarning: Bool = false) {
        self.title = title
        self.detail = detail
        self.hint = hint
        self.isWarning = isWarning
    }
}

public struct ProviderResetItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let exactDateString: String
    public let exactDateTimeString: String
    public let zoneLabel: String

    public init(
        id: String,
        label: String,
        exactDateString: String,
        exactDateTimeString: String = "",
        zoneLabel: String = ""
    ) {
        self.id = id
        self.label = label
        self.exactDateString = exactDateString
        self.exactDateTimeString = exactDateTimeString.isEmpty ? exactDateString : exactDateTimeString
        self.zoneLabel = zoneLabel
    }
}

public struct PopoverProviderViewModel: Equatable, Sendable {
    public let provider: ProviderID
    public let displayName: String
    public let subtitle: String?
    public let pools: [QuotaPoolInfo]
    public let headerAgeText: String?
    public let state: ProviderState
    public let eligibleWindows: [UsageWindow]
    /// The one clock reading this build used to choose its windows. The cell draws its reset line, pace tick and
    /// spoken text from it, not from a second read, so across a reset they cannot disagree with the rows chosen here
    /// (Neon, plan review F5, 14 Dec 2026). Required, with no `Date()` default, so no caller reads the wall clock.
    public let now: Date
    public let showsInactiveSessionWhenAbsent: Bool
    public let statusBlock: ProviderStatusBlockViewModel?
    public let coreWindows: [CoordinatorStatusItem.DisplayRow]
    public let coreSessionReported: Bool
    public let secondaryPools: [PopoverSecondaryPoolViewModel]
    public let resetItems: [ProviderResetItem]
    public let sourceDisplayName: String?
    public let sharedResetZoneLabel: String?
    public let creditsText: String?
    public let freeResetsText: String?
    public let cloudCreditText: String?
    public let purchasedCreditText: String?

    public init(
        provider: ProviderID,
        displayName: String,
        subtitle: String? = nil,
        pools: [QuotaPoolInfo] = [],
        headerAgeText: String? = nil,
        state: ProviderState,
        eligibleWindows: [UsageWindow],
        now: Date,
        showsInactiveSessionWhenAbsent: Bool = true,
        statusBlock: ProviderStatusBlockViewModel? = nil,
        coreWindows: [CoordinatorStatusItem.DisplayRow] = [],
        coreSessionReported: Bool = true,
        secondaryPools: [PopoverSecondaryPoolViewModel] = [],
        resetItems: [ProviderResetItem] = [],
        sourceDisplayName: String? = nil,
        sharedResetZoneLabel: String? = nil,
        creditsText: String? = nil,
        freeResetsText: String? = nil,
        cloudCreditText: String? = nil,
        purchasedCreditText: String? = nil
    ) {
        self.provider = provider
        self.displayName = displayName
        self.subtitle = subtitle
        self.pools = pools
        self.headerAgeText = headerAgeText
        self.state = state
        self.eligibleWindows = eligibleWindows
        self.now = now
        self.showsInactiveSessionWhenAbsent = showsInactiveSessionWhenAbsent
        self.statusBlock = statusBlock
        self.coreWindows = coreWindows
        self.coreSessionReported = coreSessionReported
        self.secondaryPools = secondaryPools
        self.resetItems = resetItems
        self.sourceDisplayName = sourceDisplayName
        self.sharedResetZoneLabel = sharedResetZoneLabel
        self.creditsText = creditsText
        self.freeResetsText = freeResetsText
        self.cloudCreditText = cloudCreditText
        self.purchasedCreditText = purchasedCreditText
    }

    /// Details holds the source, the session note and the idle rows as well as reset times. It used to need a reset row,
    /// so a reading with every window untouched lost all of it (plan review, 31 Dec 2026).
    /// A withheld limit counts too: its reading still has a source.
    public var hasDetails: Bool {
        !eligibleWindows.isEmpty || (coreWindows + secondaryPools.flatMap(\.rows)).contains { row in
            if case .withheld = row { return true }
            return false
        }
    }

    /// What the account holds beside its quota windows, one labelled row each, under the bars. They were one joined
    /// line until Mark questioned the grouping on 15 Oct 2026 (scratch/card-extras-2026-10-15/RESEARCH.md). Order: what
    /// refills a limit first, then money that expires, then money that does not. The labels are Settings' own.
    public var accountRows: [(label: String, value: String)] {
        [
            (CoordinatorStatusItem.freeResetsLabel, freeResetsText),
            (CoordinatorStatusItem.cloudCreditLabel, cloudCreditText),
            (CoordinatorStatusItem.purchasedCreditLabel, purchasedCreditText),
            (CoordinatorStatusItem.creditsLabel, creditsText)
        ].compactMap { label, value in value.map { (label: label, value: $0) } }
    }
}

public enum UsageColorBand: Sendable, Equatable {
    case normal
    case warning
    case danger

    public static func of(percentage: Double) -> UsageColorBand {
        if percentage >= 85.0 {
            return .danger
        } else if percentage >= 60.0 {
            return .warning
        } else {
            return .normal
        }
    }

    public static func of(percentage: Percentage) -> UsageColorBand {
        return of(percentage: percentage.used)
    }

    // Unified exhaustion threshold (>= 100.0) shared between severity badge and popover capacity line.
    // Added 23 Sep 2026.
    public static func isExhausted(_ percentage: Double) -> Bool {
        percentage >= 100.0
    }

    // Badge names what is left, to match the value text; thresholds unchanged.
    public static func severityBadgeText(for percentage: Double) -> String? {
        if isExhausted(percentage) {
            return "Exhausted"
        }
        switch of(percentage: percentage) {
        case .danger:
            return "Low"
        case .warning:
            return "Getting low"
        case .normal:
            return nil
        }
    }

    public var color: Color {
        switch self {
        case .normal:
            return Color.primary.opacity(0.78)
        case .warning:
            return Color(red: 232 / 255.0, green: 163 / 255.0, blue: 61 / 255.0)
        case .danger:
            return Color(red: 255 / 255.0, green: 97 / 255.0, blue: 89 / 255.0)
        }
    }

    public var nsColor: NSColor {
        switch self {
        case .normal:
            return NSColor.labelColor.withAlphaComponent(0.78)
        case .warning:
            return NSColor(red: 232 / 255.0, green: 163 / 255.0, blue: 61 / 255.0, alpha: 1.0)
        case .danger:
            return NSColor(red: 255 / 255.0, green: 97 / 255.0, blue: 89 / 255.0, alpha: 1.0)
        }
    }
}

/// The coloured badge over the menu bar finch. It fills the button and shows an 18 pt image with only the badge drawn,
/// so it centres exactly as the button centres the finch. Clicks pass through to the button, and VoiceOver reads the
/// button's label, not this view.
private final class AttentionBadgeView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
}

// NotificationCenter's addObserver and removeObserver are thread-safe, so the box is safe to touch from any isolation.
private final class WakeObserverBox: @unchecked Sendable {
    private let center: NotificationCenter
    private let token: any NSObjectProtocol

    init(center: NotificationCenter, token: any NSObjectProtocol) {
        self.center = center
        self.token = token
    }

    func remove() {
        center.removeObserver(token)
    }
}

/// A system-wide mouse-down monitor, held only while the popover is shown. Production wraps
/// `NSEvent.addGlobalMonitorForEvents`; tests record the handler and fire it by hand.
public protocol GlobalMouseDownMonitoring: Sendable {
    /// Returns the token `stop` needs, or nil when the system refused the monitor.
    func start(_ handler: @escaping @Sendable @MainActor () -> Void) -> Any?
    func stop(_ token: Any)
}

/// A global monitor's block runs on the main thread and never sees this app's own events (Apple,
/// "Monitoring Events", Cocoa Event Handling Guide), so the handler is assumed main-actor rather
/// than hopped. Mouse events need no Accessibility grant; the SDK's `NSEvent.h` gates only key
/// events.
public struct SystemGlobalMouseDownMonitor: GlobalMouseDownMonitoring {
    public init() {}

    public func start(_ handler: @escaping @Sendable @MainActor () -> Void) -> Any? {
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { _ in
            MainActor.assumeIsolated { handler() }
        }
    }

    public func stop(_ token: Any) {
        NSEvent.removeMonitor(token)
    }
}

/// Owns one monitor registration so `deinit` can stop it without reading a non-Sendable `Any`
/// token from a nonisolated context — the job `WakeObserverBox` above does for notification
/// tokens (Codex reproduced the warning on Swift 6.4, 16 Sep 2026).
private final class MouseDownMonitorBox: @unchecked Sendable {
    private let monitor: any GlobalMouseDownMonitoring
    private let token: Any

    init(monitor: any GlobalMouseDownMonitoring, token: Any) {
        self.monitor = monitor
        self.token = token
    }

    func stop() {
        monitor.stop(token)
    }
}
