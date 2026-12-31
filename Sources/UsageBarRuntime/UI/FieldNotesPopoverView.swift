import AppKit
import SwiftUI
import UsageBarDomain
import UsageBarProviders

public struct SingleProviderPopoverView: View {
    @ObservedObject public var model: CoordinatorStatusItem
    @Environment(\.displayScale) private var displayScale
    /// Content height budget for the popover (excludes 26 pt NSPopover window chrome).
    public var maxPopoverHeight: CGFloat = 600

    /// Internal chrome height (header, two dividers, and footer) outside the ScrollView.
    /// 96 pt is the header (including 11 pt capacity line + 2 pt spacing added 23 Sep 2026),
    /// two dividers and footer, pinned by testPopoverInternalChromeMeasurementPinnedAtZeroContentHeight;
    /// T2 (iii) goes red if the allowance ever understates the chrome.
    public static let internalChromeHeight: CGFloat = 96

    public static let inactiveSessionTitle = "No active session"
    public static let resettingTitle = "Resetting…"

    public init(model: CoordinatorStatusItem, maxPopoverHeight: CGFloat = 600) {
        self.model = model
        self.maxPopoverHeight = maxPopoverHeight
    }

    public var body: some View {
        let providers = model.popoverProviders()
        let allOff = model.activeProviderIDs().isEmpty
        let summary = CoordinatorStatusItem.capacitySummary(for: providers)
        let accessibilityLabel = CoordinatorStatusItem.capacityAccessibilityLabel(for: providers)

        VStack(alignment: .leading, spacing: 0) {
            header(summary: allOff ? nil : summary, accessibilityLabel: accessibilityLabel)
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 8)

            Divider()

            ScrollView(.vertical, showsIndicators: true) {
                if model.popoverView == .quota && allOff {
                    allOffBody
                } else if model.popoverView == .quota {
                    // Every row follows the user's order since v1.3 Settings (4 Nov 2026), so the pinned and
                    // unpinned split, with its "Other Providers" heading, no longer applies.
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(providers.enumerated()), id: \.element.provider) { index, providerModel in
                            if index > 0 {
                                Divider().padding(.vertical, 10)
                            }
                            providerRow(providerModel)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                } else if model.popoverView == .tokens {
                    TokensView(model: model, tokens: model.popoverTokens, initialHover: model.tokensHoverForProbe)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                } else {
                    HistoryView(
                        model: model,
                        history: model.popoverHistory,
                        showAllLinesForProbe: model.includesSessionLinesAtThirtyDaysForProbe
                    )
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                }
            }
            .frame(maxHeight: max(0, maxPopoverHeight - Self.internalChromeHeight))

            // Refresh would read nothing with every provider off, so the footer goes with the rows.
            if !allOff {
                Divider()

                footer
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
            }
        }
        .frame(width: 420)
    }

    /// Copy and layout from the mock Mark accepted on 4 Nov 2026
    /// (`scratch/v1.3-settings-2026-11-04/ProvidersMock.swift.txt`, `AllOffPopoverMock`).
    private var allOffBody: some View {
        VStack(spacing: 8) {
            Text("You've turned off every provider")
                .font(.system(size: 14, weight: .bold))
            Text("Turn one back on in Settings to see your usage here.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            Button("Open Settings…") {
                model.showProvidersSettings()
            }
            .controlSize(.regular)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    // MARK: - Header & Footer

    private func header(summary: String?, accessibilityLabel: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .center, spacing: 8) {
                Image(nsImage: IconRenderer.finchTemplateImage(size: NSSize(width: 14, height: 14)))
                    .foregroundColor(.primary)

                Text("Quota Finch")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)

                Spacer()

                viewSelector

                gearMenu
            }

            // Inset 22 pt (14 pt icon + 8 pt HStack spacing) so the line starts under "Quota Finch" title text, not under the finch.
            if let summary {
                Text(summary)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .padding(.leading, 22)
                    .accessibilityLabel(accessibilityLabel)
            }
        }
    }

    private var viewSelector: some View {
        Picker("View", selection: Binding(get: { model.popoverView }, set: { model.selectPopoverView($0) })) {
            ForEach(CoordinatorStatusItem.PopoverView.allCases, id: \.self) { choice in
                Text(choice.title).tag(choice)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.mini)
        .fixedSize()
    }

    private var gearMenu: some View {
        Menu {
            Button("Settings…") {
                model.showSettings()
            }
            .keyboardShortcut(",", modifiers: .command)

            Divider()

            Button("About Quota Finch") {
                model.showAbout()
            }

            Divider()

            Button("Quit Quota Finch") {
                model.quitAction()
            }
            .keyboardShortcut("q", modifiers: .command)
        } label: {
            Label("Settings", systemImage: "gearshape")
                .labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Settings")
    }

    // Glass stays on the one functional control; Apple's HIG puts it on
    // the functional layer only, and on 22 September glass badges (spike A)
    // read as buttons on Mark's screen. Quit left the footer on 22 September
    // because it does not need equal billing with the most useful action (Mark);
    // tint is secondary prominence so it reads as an option, not an alarm. The explicit
    // bezel colour was removed on 22 September 2026 because it rendered as the default-button fill.
    @ViewBuilder
    private var footer: some View {
        if #available(macOS 26.0, *) {
            HStack(alignment: .center, spacing: 8) {
                Spacer()

                GlassFooterButton(title: "Refresh") {
                    Task {
                        await model.performUserRefresh()
                    }
                }
                .fixedSize()
                .accessibilityLabel("Refresh")
            }
        } else {
            HStack(alignment: .center, spacing: 8) {
                Spacer()

                Button("Refresh") {
                    Task {
                        await model.performUserRefresh()
                    }
                }
                .buttonStyle(.link)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.secondary)
                .accessibilityLabel("Refresh")
            }
        }
    }

    // MARK: - Provider Row

    @ViewBuilder
    private func providerRow(_ provider: PopoverProviderViewModel) -> some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                // Provider marks were tried on 21 Sep 2026 as SF Symbol placeholders and removed the same
                // evening: Mark read the sparkle and diamond as the same vendor. A mark returns only as
                // the vendor's real logo, once its brand terms have been read (CODEX-UI-COMPARISON.md).
                Text(provider.displayName)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.primary)

                if let subtitle = provider.subtitle {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }

                if let age = provider.headerAgeText {
                    Text(CoordinatorStatusItem.abbreviateFreshness(age))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .padding(.top, 2)
                        .accessibilityLabel(age)
                }

                if provider.state.isRefreshing && provider.statusBlock == nil {
                    Text("Refreshing…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.secondary)
                        .padding(.top, 2)
                }
            }
            .frame(width: 105, alignment: .leading)

            VStack(alignment: .leading, spacing: 8) {
                if let status = provider.statusBlock {
                    statusBlockView(status, provider: provider)
                    accountRowsGrid(provider)
                } else {
                    if !provider.coreWindows.isEmpty {
                        coreQuotaGrid(provider: provider)
                    }

                    accountRowsGrid(provider)

                    if !provider.secondaryPools.isEmpty {
                        secondaryPoolsView(provider: provider)
                    }

                    if provider.hasDetails {
                        resetTimesDisclosure(provider: provider)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(provider.displayName) usage section")
    }

    // Shown through a failure or an expired reading as well: the age line says when it was true (Mark, 7 Oct 2026).
    // The Details disclosure's label-and-value Grid, set tighter (10 and 3 against 12 and 4) because these rows are
    // always open, on a card that shares the popover's height with two other providers.
    @ViewBuilder
    private func accountRowsGrid(_ provider: PopoverProviderViewModel) -> some View {
        let rows = provider.accountRows
        if !rows.isEmpty {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 3) {
                ForEach(rows, id: \.label) { row in
                    GridRow {
                        Text(row.label)
                            .foregroundColor(.secondary)
                        Text(row.value)
                            .foregroundColor(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .font(.system(size: 12))
        }
    }

    // MARK: - Status Block

    @ViewBuilder
    private func statusBlockView(_ status: ProviderStatusBlockViewModel, provider: PopoverProviderViewModel) -> some View {
        // A standard component per Apple HIG, replacing the hand-drawn card and stripe;
        // chosen from spike B on 22 September.
        GroupBox {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if status.isWarning {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(warningColor)
                    } else {
                        Image(systemName: "info.circle")
                            .foregroundColor(.secondary)
                    }

                    Text(status.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary)
                }

                Text(status.detail)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let hint = status.hint, !hint.isEmpty {
                    Text(hint)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }

                if case .unavailable(let reason) = provider.state.status {
                    if reason == .authorizationNeededNotAsked || reason == .authorizationDeclined || reason == .credentialUnreadable {
                        Button("Refresh") {
                            Task {
                                await model.performUserRefresh()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .padding(.top, 4)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Core Quota Grid

    // Mark's decision 21 Sep 2026: equal-width tracks for single- and multi-window providers
    // (week-only provider matches session track width of multi-window providers).
    @ViewBuilder
    private func coreQuotaGrid(provider: PopoverProviderViewModel) -> some View {
        let slots = CoordinatorStatusItem.coreSlots(
            rows: provider.coreWindows,
            sessionReported: provider.coreSessionReported
        )
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                coreSlotView(slots.session, period: .session, provider: provider)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                coreSlotView(slots.week, period: .weekly, provider: provider)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            let statusItems = CoordinatorStatusItem.statusRowItems(session: slots.session, week: slots.week)
            if !statusItems.isEmpty {
                HStack(spacing: 12) {
                    ForEach(statusItems) { item in
                        Label {
                            Text(item.text).foregroundColor(.primary)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(item.band.color)
                        }
                        .font(.system(size: 12, weight: .semibold))
                    }
                }
                .accessibilityHidden(true)
            }
            ForEach(slots.rest) { row in
                cellView(row: row, provider: provider)
            }
        }
    }

    @ViewBuilder
    private func coreSlotView(
        _ slot: CoordinatorStatusItem.CoreSlot,
        period: QuotaPeriod,
        provider: PopoverProviderViewModel
    ) -> some View {
        switch slot {
        case .row(let row):
            cellView(row: row, provider: provider)
        case .blank:
            Color.clear
        case .notReported:
            notReportedSlotView(period: period, provider: provider)
        }
    }

    @ViewBuilder
    private func notReportedSlotView(
        period: QuotaPeriod,
        provider: PopoverProviderViewModel
    ) -> some View {
        let label = CoordinatorStatusItem.windowLabel(for: period)
        let poolName = provider.pools.first?.displayName ?? ""
        let a11yLabel = notReportedSlotAccessibilityLabel(provider: provider, poolName: poolName)

        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.secondary)

            Text("Not reported")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(a11yLabel)
    }

    private func notReportedSlotAccessibilityLabel(
        provider: PopoverProviderViewModel,
        poolName: String
    ) -> String {
        var a11yParts = [provider.displayName]
        if !poolName.isEmpty {
            a11yParts.append(poolName)
        }
        a11yParts.append("5-hour session")
        a11yParts.append("not reported by the provider")
        if let age = provider.headerAgeText {
            a11yParts.append(age)
        }
        return a11yParts.joined(separator: ", ")
    }

    // MARK: - Secondary Pools

    private func secondaryPoolsView(provider: PopoverProviderViewModel) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(provider.secondaryPools) { pool in
                DisclosureGroup(isExpanded: Binding(
                    get: { model.isPoolExpanded(provider: provider.provider, pool: pool.pool) },
                    set: { expanded in
                        if expanded != model.isPoolExpanded(provider: provider.provider, pool: pool.pool) {
                            model.togglePoolExpanded(provider: provider.provider, pool: pool.pool)
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(pool.rows) { row in
                            cellView(row: row, provider: provider, secondaryPoolName: pool.displayName)
                        }
                        let statusItems = CoordinatorStatusItem.statusRowItems(rows: pool.rows)
                        if !statusItems.isEmpty {
                            HStack(spacing: 12) {
                                ForEach(statusItems) { item in
                                    Label {
                                        Text(item.text).foregroundColor(.primary)
                                    } icon: {
                                        Image(systemName: "exclamationmark.triangle.fill").foregroundColor(item.band.color)
                                    }
                                    .font(.system(size: 12, weight: .semibold))
                                }
                            }
                            .accessibilityHidden(true)
                        }
                    }
                    .padding(.top, 6)
                } label: {
                    let isExpanded = model.isPoolExpanded(provider: provider.provider, pool: pool.pool)
                    let badge = (!isExpanded) ? pool.collapsedBadge : nil
                    Button(action: {
                        model.togglePoolExpanded(provider: provider.provider, pool: pool.pool)
                    }) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(isExpanded ? pool.displayName : pool.collapsedTitle)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.primary)
                            if let badge {
                                Label {
                                    Text(badge).foregroundColor(.primary)
                                } icon: {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundColor(pool.collapsedBand?.color ?? UsageColorBand.danger.color)
                                }
                                .labelStyle(.titleAndIcon)
                                .font(.system(size: 12, weight: .semibold))
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(SingleProviderPopoverView.foldedPoolAccessibilityLabel(
                        poolName: pool.displayName,
                        valueText: pool.collapsedValueText,
                        badge: badge,
                        isExpanded: isExpanded
                    ))
                }
                .font(.system(size: 12))
            }
        }
    }

    private func resetTimesDisclosure(provider: PopoverProviderViewModel) -> some View {
        DisclosureGroup(isExpanded: Binding(
            get: { model.isResetTimesExpanded(provider: provider.provider) },
            set: { expanded in
                if expanded != model.isResetTimesExpanded(provider: provider.provider) {
                    model.toggleResetTimesExpanded(provider: provider.provider)
                }
            }
        )) {
            VStack(alignment: .leading, spacing: 4) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
                    if let source = provider.sourceDisplayName {
                        GridRow {
                            Text("Source")
                                .foregroundColor(.secondary)
                            Text(source)
                                .foregroundColor(.primary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if !provider.coreWindows.isEmpty {
                        let slots = CoordinatorStatusItem.coreSlots(
                            rows: provider.coreWindows,
                            sessionReported: provider.coreSessionReported
                        )
                        if slots.session == .notReported {
                            GridRow {
                                Text("Session limit")
                                    .foregroundColor(.secondary)
                                Text("not reported by \(provider.displayName)")
                                    .foregroundColor(.primary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    ForEach(provider.eligibleWindows.filter { $0.semantics == .idleRolling }, id: \.compositeIdentity) { win in
                        GridRow {
                            Text(CoordinatorStatusItem.rowWindowLabel(for: win, pools: provider.pools))
                                .foregroundColor(.secondary)
                            Text("No usage reported; window rolls while idle")
                                .foregroundColor(.primary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    ForEach(provider.resetItems) { item in
                        GridRow {
                            Text("\(item.label) reset")
                                .foregroundColor(.secondary)
                            Text(provider.sharedResetZoneLabel != nil ? item.exactDateTimeString : item.exactDateString)
                                .foregroundColor(.primary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(item.label) reset: \(item.exactDateString)")
                    }
                }
                .font(.system(size: 12))

                if let zone = provider.sharedResetZoneLabel {
                    Text("Times shown in \(zone)")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .padding(.top, 2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
        } label: {
            let isExpanded = model.isResetTimesExpanded(provider: provider.provider)
            Button(action: {
                model.toggleResetTimesExpanded(provider: provider.provider)
            }) {
                Text("Details")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(provider.displayName) details: exact times and source, \(isExpanded ? "expanded" : "collapsed")")
        }
        .padding(.top, 0)
    }

    // MARK: - Quota Cell View

    @ViewBuilder
    private func cellView(
        row: CoordinatorStatusItem.DisplayRow,
        provider: PopoverProviderViewModel,
        secondaryPoolName: String? = nil
    ) -> some View {
        switch row {
        case .active(let win):
            let label = CoordinatorStatusItem.windowLabel(for: win.period)
            let usedPct = win.used.used
            let valueText = CoordinatorStatusItem.formatRemainingPercentage(win.used)
            let (valNumber, valSuffix) = CoordinatorStatusItem.remainingParts(win.used)
            // The build's own clock reading, so the reset line and the tick agree with the rows it chose (D5).
            let resetLine = CoordinatorStatusItem.resetLine(window: win, now: provider.now)
            let paceFraction = CoordinatorStatusItem.paceTimeLeftFraction(window: win, now: provider.now)
            let paceText = paceFraction.map(CoordinatorStatusItem.formatPaceTimeLeft)
            let badgeText = UsageColorBand.severityBadgeText(for: usedPct)
            let trackFillWidthFraction = (100.0 - usedPct) / 100.0

            let poolName = secondaryPoolName ?? provider.pools.first(where: { $0.pool == win.pool })?.displayName ?? win.pool.rawValue
            let periodName = win.period == .session ? "5-hour session" : (win.period == .weekly ? "Weekly" : win.period.rawValue)
            let a11yLabel = SingleProviderPopoverView.quotaCellAccessibilityLabel(
                providerName: provider.displayName,
                poolName: poolName,
                periodName: periodName,
                valueText: valueText,
                badgeText: badgeText,
                resetText: resetLine?.text,
                resetHelp: resetLine?.help,
                headerAgeText: provider.headerAgeText,
                paceTimeLeft: paceText
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)

                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(valNumber)
                        .font(.system(size: 16, weight: .bold))
                        .monospacedDigit()
                        .foregroundColor(.primary)

                    if !valSuffix.isEmpty {
                        Text(valSuffix)
                            .font(.system(size: 12, weight: .regular))
                            .foregroundColor(.secondary)
                    }
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

                // Gauge track: 6pt height, 3pt cornerRadius. One Canvas draws the track, the fill and the pace tick's
                // gap, as CodexBar does (`UsageProgressBar.swift:71-74`). SwiftUI's `.compositingGroup` and `.blendMode`
                // broke CodexBar's status item on macOS 26 (its issue 805), and on 14 Dec 2026 they cut no pixels in
                // our probe (prototype 2). The gap shows the popover's background each side of the mark, so the mark
                // keeps its contrast on any fill. Plan: docs/superpowers/plans/2026-12-14-pace-tick-and-codex-untouched.md.
                let bar = GeometryReader { geo in
                    let tickX = paceFraction.flatMap {
                        Self.paceTickX(fraction: $0, barWidth: geo.size.width, barMinX: geo.frame(in: .global).minX,
                                       scale: displayScale)
                    }
                    Canvas { context, size in
                        let radius = size.height / 2
                        context.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: radius),
                                     with: .color(trackBg))
                        if trackFillWidthFraction > 0 {
                            let width = max(0, size.width * trackFillWidthFraction)
                            context.fill(Path(roundedRect: CGRect(x: 0, y: 0, width: width, height: size.height),
                                              cornerRadius: min(radius, width / 2)),
                                         with: .color(gaugeBarColor(for: usedPct)))
                        }
                        if let tickX {
                            context.blendMode = .destinationOut
                            context.fill(Path(CGRect(x: tickX - 2, y: 0, width: 4, height: size.height)), with: .color(.black))
                            context.blendMode = .normal
                        }
                    }
                    // The mark stands 3 pt above and below the 6 pt bar, past the Canvas, so it is an overlay. Opaque
                    // `textColor`: `Color.primary` is `labelColor`, which carries its own alpha (Neon, design review F2).
                    // The app has no localisations, so `.topLeading` is always the Canvas's left.
                    .overlay(alignment: .topLeading) {
                        if let tickX {
                            RoundedRectangle(cornerRadius: 1)
                                .fill(Color(nsColor: .textColor))
                                .frame(width: 2, height: 12)
                                .offset(x: tickX - 1, y: -3)
                        }
                    }
                }
                .frame(height: 6)
                .padding(.vertical, 2)
                if let paceText {
                    bar.help(paceText)
                } else {
                    bar
                }

                if win.semantics == .fixedBoundary, let resetText = resetLine?.text {
                    let textView = Text(resetText)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    if let help = resetLine?.help {
                        textView.help(help)
                    } else {
                        textView
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(a11yLabel)

        case .inactiveSession(let pool):
            let label = CoordinatorStatusItem.windowLabel(for: .session)
            let poolName = secondaryPoolName ?? provider.pools.first(where: { $0.pool == pool })?.displayName ?? pool.rawValue
            let a11yLabel = inactiveSessionAccessibilityLabel(provider: provider, poolName: poolName)

            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)

                Text(SingleProviderPopoverView.inactiveSessionTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(a11yLabel)

        case .resetting(let pool, let period):
            let label = CoordinatorStatusItem.windowLabel(for: period)
            let poolName = secondaryPoolName ?? provider.pools.first(where: { $0.pool == pool })?.displayName ?? pool.rawValue
            let periodName = period == .session ? "5-hour session" : (period == .weekly ? "Weekly" : period.rawValue)
            let a11yLabel = SingleProviderPopoverView.resettingSlotAccessibilityLabel(
                providerName: provider.displayName,
                poolName: poolName,
                periodName: periodName,
                headerAgeText: provider.headerAgeText
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)

                Text(SingleProviderPopoverView.resettingTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(a11yLabel)

        case .withheld(let limit):
            let poolName = secondaryPoolName ?? provider.pools.first(where: { $0.pool == limit.pool })?.displayName ?? limit.pool.rawValue
            let a11yLabel = SingleProviderPopoverView.withheldSlotAccessibilityLabel(
                providerName: provider.displayName,
                poolName: poolName,
                periodName: limit.period == .session ? "5-hour session" : "Weekly",
                reason: limit.reason,
                headerAgeText: provider.headerAgeText
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(CoordinatorStatusItem.windowLabel(for: limit.period))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)

                Text(SingleProviderPopoverView.withheldTitle(limit.reason))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.secondary)
                    // "Weekly limit reached" is wider than a half-width slot, so it wraps rather than ends in "…".
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(a11yLabel)
        }
    }

    /// The screen shows "<1% left" and ">40% left" to save width. VoiceOver reads "<" and ">" as symbols, so the
    /// spoken label says the words, as the freshness line does (Fable P3-3, 10 Oct 2026).
    static func spokenPercentText(_ text: String) -> String {
        if text.hasPrefix("<") { return "less than " + text.dropFirst() }
        if text.hasPrefix(">") { return "more than " + text.dropFirst() }
        return text
    }

    /// A folded pool says its value and badge only while folded; open, its cells speak for themselves.
    static func foldedPoolAccessibilityLabel(poolName: String, valueText: String?, badge: String?, isExpanded: Bool) -> String {
        var parts = [poolName]
        if !isExpanded, let valueText {
            parts.append(spokenPercentText(valueText))
        }
        if let badge {
            parts.append(badge)
        }
        parts.append(isExpanded ? "expanded" : "collapsed")
        return parts.joined(separator: ", ")
    }

    /// Where the pace tick's centre sits on a bar `barWidth` wide whose left edge is at `barMinX` in the window. The
    /// centre lands on a device pixel of the window, not of the bar, because a bar can start on a half point: the
    /// right-hand column starts at 275.5 pt, a whole pixel at 2x and half of one at 1x (Neon, stage review S3).
    /// Unsnapped, the gap ended half a pixel short on one side of every tick (Neon, plan review B1). The centre stays
    /// at least 1 pt inside each end after snapping, so the 2 pt mark is never cut in half. No tick on a bar under
    /// 8 pt, where the 4 pt cut would take half the bar.
    static func paceTickX(fraction: Double, barWidth: CGFloat, barMinX: CGFloat, scale: CGFloat) -> CGFloat? {
        guard barWidth >= 8 else { return nil }
        func snapped(_ x: CGFloat, _ rule: FloatingPointRoundingRule) -> CGFloat {
            ((barMinX + x) * scale).rounded(rule) / scale - barMinX
        }
        let lowest = snapped(1, .up)
        let highest = snapped(barWidth - 1, .down)
        return min(max(snapped(barWidth * CGFloat(fraction), .toNearestOrAwayFromZero), lowest), highest)
    }

    static func quotaCellAccessibilityLabel(
        providerName: String,
        poolName: String,
        periodName: String,
        valueText: String,
        badgeText: String?,
        resetText: String?,
        resetHelp: String?,
        headerAgeText: String?,
        paceTimeLeft: String? = nil
    ) -> String {
        var a11yParts = [providerName, poolName, periodName, spokenPercentText(valueText)]
        if let badge = badgeText {
            a11yParts.append(badge)
        }
        if let reset = resetText {
            a11yParts.append(reset)
        }
        if let help = resetHelp {
            a11yParts.append(help)
        }
        if let pace = paceTimeLeft {
            a11yParts.append(pace)
        }
        if let age = headerAgeText {
            a11yParts.append(age)
        }
        return a11yParts.joined(separator: ", ")
    }

    private func inactiveSessionAccessibilityLabel(
        provider: PopoverProviderViewModel,
        poolName: String
    ) -> String {
        var a11yParts = [provider.displayName, poolName, "5-hour session", Self.inactiveSessionTitle]
        if let age = provider.headerAgeText {
            a11yParts.append(age)
        }
        return a11yParts.joined(separator: ", ")
    }

    public static func resettingSlotAccessibilityLabel(
        providerName: String,
        poolName: String,
        periodName: String,
        headerAgeText: String?
    ) -> String {
        var a11yParts = [providerName, poolName, periodName, "resetting"]
        if let age = headerAgeText {
            a11yParts.append(age)
        }
        return a11yParts.joined(separator: ", ")
    }

    static func withheldTitle(_ reason: WithheldWindow.Reason) -> String {
        switch reason {
        case .weeklyLimitReached: return "Weekly limit reached"
        case .unavailable: return "Unavailable"
        }
    }

    static func withheldSlotAccessibilityLabel(
        providerName: String,
        poolName: String,
        periodName: String,
        reason: WithheldWindow.Reason,
        headerAgeText: String?
    ) -> String {
        [providerName, poolName, periodName, withheldTitle(reason).lowercased(), headerAgeText]
            .compactMap { $0 }
            .joined(separator: ", ")
    }

    // MARK: - Theme & Color Helpers

    private func gaugeBarColor(for percentage: Double) -> Color {
        switch UsageColorBand.of(percentage: percentage) {
        case .danger:
            return UsageColorBand.danger.color
        case .warning:
            return UsageColorBand.warning.color
        case .normal:
            return accentColor
        }
    }

    private var accentColor: Color { Color.accentColor }
    private var warningColor: Color { UsageColorBand.warning.color }
    private var trackBg: Color { Color.secondary.opacity(0.18) }
}

// The SwiftUI glass style was measured on 22 September to be invisible to a
// headless test (no NSButton, empty accessibility tree), so the AppKit bezel
// is used and the tall scroller test keeps working. Bezel colour was removed
// because it rendered as a default-button fill rather than subtle tinting.
private struct GlassFooterButton: NSViewRepresentable {
    let title: String
    let action: () -> Void

    final class Coordinator: NSObject {
        var action: () -> Void
        init(_ action: @escaping () -> Void) {
            self.action = action
        }
        @objc func fire(_ sender: Any?) {
            action()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(action)
    }

    func makeNSView(context: Context) -> NSButton {
        let b = NSButton(title: title, target: context.coordinator, action: #selector(Coordinator.fire(_:)))
        if #available(macOS 26.0, *) {
            b.bezelStyle = .glass
            b.tintProminence = .secondary
        }
        b.controlSize = .regular
        b.setContentHuggingPriority(.required, for: .horizontal)
        return b
    }

    func updateNSView(_ b: NSButton, context: Context) {
        b.title = title
        context.coordinator.action = action
    }
}
