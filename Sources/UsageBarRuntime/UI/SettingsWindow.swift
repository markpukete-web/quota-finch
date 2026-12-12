import AppKit
import SwiftUI
import UsageBarDomain
import UsageBarProviders

public struct EarlierProblemViewModel: Equatable, Sendable {
    public let time: String
    public let title: String
    public let action: String
    public let footnote: String

    public init(time: String, title: String, action: String, footnote: String = "Since Quota Finch started") {
        self.time = time
        self.title = title
        self.action = action
        self.footnote = footnote
    }
}

public struct SettingsConnectionViewModel: Equatable, Sendable {
    public let lastSuccessfulSource: String
    public let lastSuccessfulRead: String
    public let statusTitle: String
    public let statusDetail: String?
    public let statusHint: String?
    public let isWarning: Bool
    public let checkInterval: String
    public let nextCheck: String?
    public let earlierProblem: EarlierProblemViewModel?
    public let details: String?
    public let creditsText: String?
    public let freeResetsText: String?
    public let cloudCreditText: String?
    public let purchasedCreditText: String?
    public let monthlySpendText: String?
    /// Shows "Refresh" beside the hint: true for a failure and for an expired reading, on a provider that is on
    /// (v1.3 plan, Task 6).
    public let canRetryNow: Bool
    /// The provider is off. Its hint stays in the status block, as the mock shows, and gets no "What to do" row.
    public let isOff: Bool

    public init(
        lastSuccessfulSource: String,
        lastSuccessfulRead: String,
        statusTitle: String,
        statusDetail: String?,
        statusHint: String?,
        isWarning: Bool,
        checkInterval: String,
        nextCheck: String?,
        earlierProblem: EarlierProblemViewModel?,
        details: String?,
        creditsText: String? = nil,
        freeResetsText: String? = nil,
        cloudCreditText: String? = nil,
        purchasedCreditText: String? = nil,
        monthlySpendText: String? = nil,
        canRetryNow: Bool = false,
        isOff: Bool = false
    ) {
        self.lastSuccessfulSource = lastSuccessfulSource
        self.lastSuccessfulRead = lastSuccessfulRead
        self.statusTitle = statusTitle
        self.statusDetail = statusDetail
        self.statusHint = statusHint
        self.isWarning = isWarning
        self.checkInterval = checkInterval
        self.nextCheck = nextCheck
        self.earlierProblem = earlierProblem
        self.details = details
        self.creditsText = creditsText
        self.freeResetsText = freeResetsText
        self.cloudCreditText = cloudCreditText
        self.purchasedCreditText = purchasedCreditText
        self.monthlySpendText = monthlySpendText
        self.canRetryNow = canRetryNow
        self.isOff = isOff
    }
}

public struct ConnectionSettingsSection: View {
    public let connection: SettingsConnectionViewModel
    /// Runs on "Refresh". Nil draws no button.
    public let retry: (() -> Void)?

    public init(connection: SettingsConnectionViewModel, retry: (() -> Void)? = nil) {
        self.connection = connection
        self.retry = retry
    }

    public var body: some View {
        Section("Connection") {
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Status") {
                    Text(connection.statusTitle)
                        .foregroundColor(connection.isWarning ? .red : .primary)
                }
                if let detail = connection.statusDetail {
                    Text(detail)
                        .font(.callout)
                        .foregroundColor(.secondary)
                }
                if connection.isOff, let hint = connection.statusHint {
                    Text(hint)
                        .font(.callout)
                        .foregroundColor(.secondary)
                }
            }

            // The hint in its own row, leading with what to do (v1.3 mock, 4 Nov 2026). Off keeps its hint above.
            if !connection.isOff, let hint = connection.statusHint {
                VStack(alignment: .leading, spacing: 10) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("What to do").fontWeight(.semibold)
                            Text(hint)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } icon: {
                        Image(systemName: "wrench.and.screwdriver")
                            .foregroundStyle(.tint)
                    }
                    if connection.canRetryNow, let retry {
                        HStack {
                            Spacer()
                            Button("Refresh", action: retry)
                        }
                    }
                }
            }

            LabeledContent("Last successful source", value: connection.lastSuccessfulSource)

            LabeledContent("Last successful read", value: connection.lastSuccessfulRead)

            if let creditsText = connection.creditsText {
                LabeledContent(CoordinatorStatusItem.creditsLabel, value: creditsText)
            }

            if let freeResetsText = connection.freeResetsText {
                LabeledContent(CoordinatorStatusItem.freeResetsLabel, value: freeResetsText)
            }

            if let cloudCreditText = connection.cloudCreditText {
                LabeledContent(CoordinatorStatusItem.cloudCreditLabel, value: cloudCreditText)
            }

            if let purchasedCreditText = connection.purchasedCreditText {
                LabeledContent(CoordinatorStatusItem.purchasedCreditLabel, value: purchasedCreditText)
            }

            if let monthlySpendText = connection.monthlySpendText {
                LabeledContent("Extra usage", value: monthlySpendText)
            }

            LabeledContent("Check interval", value: connection.checkInterval)

            if let nextCheck = connection.nextCheck {
                LabeledContent("Next check", value: nextCheck)
            }

            if let earlier = connection.earlierProblem {
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("Earlier problem") {
                        Text("\(earlier.title) at \(earlier.time)")
                            .foregroundColor(.secondary)
                    }
                    Text(earlier.action)
                        .font(.callout)
                        .foregroundColor(.secondary)
                    Text(earlier.footnote)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            if let details = connection.details, !details.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Details")
                    Text(details)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        }
    }
}

public struct GeneralSettingsPane: View {
    @ObservedObject var model: CoordinatorStatusItem

    public init(model: CoordinatorStatusItem) {
        self.model = model
    }

    public var body: some View {
        Form {
            Section("Appearance") {
                Picker("Appearance", selection: Binding(
                    get: { model.savedAppearance },
                    set: { model.selectAppearance($0) }
                )) {
                    ForEach(AppearancePreference.allCases, id: \.self) { pref in
                        Text(pref.displayName).tag(pref)
                    }
                }
            }
            if model.loginItemStatus != nil {
                Section("Startup") {
                    Toggle("Open at login", isOn: Binding(
                        get: { model.loginItemStatus == .enabled || model.loginItemStatus == .requiresApproval },
                        set: { model.setOpenAtLogin($0) }
                    ))
                    if model.loginItemStatus == .requiresApproval {
                        Text("Waiting for your approval in System Settings.")
                            .font(.callout)
                            .foregroundColor(.secondary)
                        Button("Open Login Items Settings…") {
                            model.openLoginItemSettings()
                        }
                    } else if case .unknown(let n) = model.loginItemStatus {
                        Text("macOS reported a login item state this app does not know (\(n)).")
                            .font(.callout)
                            .foregroundColor(.secondary)
                    }
                    if let error = model.loginItemError {
                        Text(error)
                            .font(.callout)
                            .foregroundColor(.secondary)
                    }
                }
            }
            Section("Notifications") {
                Toggle("Notify when a limit is low or used up", isOn: Binding(
                    get: { model.limitNotificationsEnabled },
                    set: { model.setLimitNotificationsEnabled($0) }
                ))
                if model.limitNotificationPermission == .refused {
                    Text("Notifications are off for Quota Finch in System Settings.")
                        .font(.callout)
                        .foregroundColor(.secondary)
                    Button("Open Notification Settings…") {
                        model.openNotificationSettings()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            model.refreshLoginItemStatus()
            model.refreshLimitNotificationPermission()
        }
    }
}

/// One switch per account row the provider owns. The list is fixed, not taken from the last reading, so a row
/// hidden while it showed can be shown again when it has no value (plan 2026-11-12-card-row-switches.md). Below
/// Connection: above it, the Claude pane outgrew the 500-point window and pushed Connection's values below the fold.
/// The switches are set once, Connection is read whenever a number looks wrong (Mark, 12 Nov 2026).
public struct CardRowsSection: View {
    @ObservedObject var model: CoordinatorStatusItem
    public let provider: ProviderID

    public init(model: CoordinatorStatusItem, provider: ProviderID) {
        self.model = model
        self.provider = provider
    }

    public var body: some View {
        let rows = CardRow.rows(for: provider)
        if !rows.isEmpty {
            Section {
                ForEach(rows, id: \.self) { row in
                    Toggle(row.label, isOn: Binding(
                        get: { !(model.hiddenCardRows[provider]?.contains(row) ?? false) },
                        set: { model.setCardRow(row, for: provider, shown: $0) }
                    ))
                }
            } header: {
                Text("On the card")
            } footer: {
                Text("Hiding a row changes the card only.")
                    .font(.callout)
                    .foregroundColor(.secondary)
            }
        }
    }
}

public struct ClaudeSettingsPane: View {
    @ObservedObject var model: CoordinatorStatusItem

    public init(model: CoordinatorStatusItem) {
        self.model = model
    }

    public var body: some View {
        Form {
            Section("Source") {
                Picker("Source", selection: Binding(
                    get: { model.savedClaudeSource },
                    set: { model.selectClaudeSource($0) }
                )) {
                    ForEach(ClaudeSource.allCases, id: \.self) { source in
                        Text(source.displayName).tag(source)
                    }
                }
                .pickerStyle(.radioGroup)

                Button(model.isClaudeDesktopSetupRunning ? "Setting up Claude Desktop…" : "Set up Claude Desktop…") {
                    Task { await model.runClaudeDesktopSetup() }
                }
                .disabled(!model.canRunClaudeDesktopSetup)

                if model.providerSelection.off.contains(.claude) {
                    Text("Turn Claude on to set it up.")
                        .font(.callout)
                        .foregroundColor(.secondary)
                }

                if let result = model.claudeDesktopSetupResultText {
                    Text(result)
                        .font(.callout)
                        .foregroundColor(.secondary)
                }

                if model.claudeSourceAppliesNextLaunch {
                    Text(model.claudeSourceStatusText())
                        .font(.callout)
                        .foregroundColor(.secondary)
                }
            }

            ConnectionSettingsSection(connection: model.settingsConnection(for: .claude, now: model.clock.now), retry: { Task { await model.performUserRefresh() } })

            CardRowsSection(model: model, provider: .claude)
        }
        .formStyle(.grouped)
    }
}

public struct CodexSettingsPane: View {
    @ObservedObject var model: CoordinatorStatusItem

    public init(model: CoordinatorStatusItem) {
        self.model = model
    }

    public var body: some View {
        Form {
            ConnectionSettingsSection(connection: model.settingsConnection(for: .codex, now: model.clock.now), retry: { Task { await model.performUserRefresh() } })

            CardRowsSection(model: model, provider: .codex)
        }
        .formStyle(.grouped)
    }
}

public struct AntigravitySettingsPane: View {
    @ObservedObject var model: CoordinatorStatusItem

    public init(model: CoordinatorStatusItem) {
        self.model = model
    }

    public var body: some View {
        Form {
            ConnectionSettingsSection(connection: model.settingsConnection(for: .antigravity, now: model.clock.now), retry: { Task { await model.performUserRefresh() } })
        }
        .formStyle(.grouped)
    }
}

/// The Providers tab: every provider in Mark's order on the left, today's pane for the selected one on the right.
/// The list's 200 points and its two notes follow the v1.3 mock (4 Nov 2026,
/// `scratch/v1.3-settings-2026-11-04/ProvidersMock.swift.txt`). Drag to reorder uses `.onMove`, as CodexBar does
/// (`PreferencesSidebar.swift:70-81`).
public struct ProvidersSettingsPane: View {
    @ObservedObject var model: CoordinatorStatusItem

    public init(model: CoordinatorStatusItem) {
        self.model = model
    }

    public var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                List(selection: Binding(
                    get: { model.settingsSelectedProvider },
                    set: { model.settingsSelectedProvider = $0 }
                )) {
                    ForEach(model.providerSelection.order, id: \.self) { provider in
                        row(provider).tag(provider)
                    }
                    .onMove { model.moveProviders(fromOffsets: $0, toOffset: $1) }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)

                VStack(alignment: .leading, spacing: 6) {
                    Label("Ticked providers are checked for usage. Untick one to stop all checks, not just hide it.", systemImage: "checkmark.square")
                    Label("Drag a provider to change its place in the popover.", systemImage: "line.3.horizontal")
                }
                .labelStyle(ProvidersNoteLabelStyle())
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
            .frame(width: 200)
            .background(.regularMaterial)

            Divider()

            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private func row(_ provider: ProviderID) -> some View {
        let name = model.providerDisplayName(provider)
        let isOn = !model.providerSelection.off.contains(provider)
        return HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .font(.system(size: 11))
                .accessibilityHidden(true)
            Text(name)
                .foregroundStyle(isOn ? .primary : .secondary)
            Spacer()
            Toggle("Check \(name) usage", isOn: Binding(
                get: { !model.providerSelection.off.contains(provider) },
                set: { model.setProvider(provider, on: $0) }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .help(Self.checkboxText(name: name, isOn: isOn))
            .accessibilityLabel(Self.checkboxText(name: name, isOn: isOn))
        }
        .padding(.vertical, 3)
    }

    /// The checkbox's tooltip and accessibility label share this text, which says what ticking does
    /// (design, refinement 1).
    static func checkboxText(name: String, isOn: Bool) -> String {
        isOn ? "Checking \(name) usage. Untick to stop." : "Not checking \(name). Tick to start."
    }

    @ViewBuilder private var detail: some View {
        let selected = model.settingsSelectedProvider ?? model.providerSelection.order.first
        if selected == .claude {
            ClaudeSettingsPane(model: model)
        } else if selected == .codex {
            CodexSettingsPane(model: model)
        } else if selected == .antigravity {
            AntigravitySettingsPane(model: model)
        } else if let selected {
            Form {
                ConnectionSettingsSection(connection: model.settingsConnection(for: selected, now: model.clock.now), retry: { Task { await model.performUserRefresh() } })
            }
            .formStyle(.grouped)
        }
    }
}

/// Icon in a fixed 14-point column so both notes' text starts at the same edge, as in the mock.
struct ProvidersNoteLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            configuration.icon.frame(width: 14)
            configuration.title.fixedSize(horizontal: false, vertical: true)
        }
    }
}

@MainActor
public final class SettingsTabViewController: NSTabViewController {
    override public func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        if let label = tabViewItem?.label {
            view.window?.title = label
        }
    }
}

// An AppKit window with NSTabViewController rather than a SwiftUI Settings scene. Quota Finch is an
// accessory app with no SwiftUI App lifecycle and no main menu, so nothing supplies the Settings…
// command, Command-W or the per-tab window title for free; each is handled explicitly here.
@MainActor
public final class SettingsWindowController: NSWindowController {
    public init(model: CoordinatorStatusItem, appearance: NSAppearance?) {
        // Both tabs share one content size so switching never resizes, a short pane leaves space below, a long one
        // scrolls inside its grouped Form. 720 wide because the Providers list takes 200 points (v1.3 mock, 4 Nov 2026).
        let contentSize = NSSize(width: 720, height: 500)
        let window = CommandWClosingWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .preference
        window.appearance = appearance
        // The window is reused for the life of the process. On 2026-09-24 it was closed on a desktop
        // that was then deleted, and afterwards belonged to no Space and could not be shown
        // (scratch/settings-orphaned-space-2026-09-24/). The flag is CodexBar's
        // (PreferencesView.swift:254-268), assigned whole because .canJoinAllSpaces excludes
        // .moveToActiveSpace; CodexBar's .fullScreenAuxiliary is left out because nothing here
        // shows it working over another app's full-screen Space.
        window.collectionBehavior = [.moveToActiveSpace]

        let tabVC = SettingsTabViewController()
        tabVC.tabStyle = .toolbar

        let generalHosting = NSHostingController(rootView: GeneralSettingsPane(model: model))
        generalHosting.preferredContentSize = contentSize
        generalHosting.sizingOptions = []
        let generalItem = NSTabViewItem(viewController: generalHosting)
        generalItem.label = "General"
        generalItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "General")

        let providersHosting = NSHostingController(rootView: ProvidersSettingsPane(model: model))
        providersHosting.preferredContentSize = contentSize
        providersHosting.sizingOptions = []
        let providersItem = NSTabViewItem(viewController: providersHosting)
        providersItem.label = "Providers"
        providersItem.image = NSImage(systemSymbolName: "list.bullet", accessibilityDescription: "Providers")

        tabVC.tabViewItems = [generalItem, providersItem]
        window.contentViewController = tabVC
        // Assigning the tab controller sizes the window to the controller's initial view, 500 wide, before the tab's
        // preferred size applies. Centring then left a 720-wide window 110 points right of centre (6 Nov 2026).
        window.setContentSize(contentSize)
        // Initialized here because the test presenter never calls showWindow,
        // and calling it in tests would make the window key.
        let idx = tabVC.selectedTabViewItemIndex
        if idx >= 0, idx < tabVC.tabViewItems.count {
            window.title = tabVC.tabViewItems[idx].label
        } else {
            window.title = "General"
        }
        window.center()

        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func selectProvidersTab() {
        guard let tabVC = window?.contentViewController as? NSTabViewController,
              let index = tabVC.tabViewItems.firstIndex(where: { $0.label == "Providers" }) else { return }
        tabVC.selectedTabViewItemIndex = index
    }
}
