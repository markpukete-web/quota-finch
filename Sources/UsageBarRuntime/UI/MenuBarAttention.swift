import Foundation
import UsageBarDomain

/// One limit behind a badge: the provider, the card's name for the pool when the window is outside the core pool,
/// and the period. The period is named because a used-up week and a used-up 5-hour window recover at very different
/// times (Codex re-check N2, 12 Dec 2026).
struct MenuBarAttentionLimit: Hashable, Sendable {
    let provider: ProviderID
    let poolName: String?
    let period: QuotaPeriod

    init(provider: ProviderID, poolName: String?, period: QuotaPeriod) {
        self.provider = provider
        self.poolName = poolName
        self.period = period
    }
}

/// A badge band. A window is in at most one, its highest: Exhausted at 100% or more on any window, else Low at 85% or
/// more on a 5-hour window.
enum MenuBarAttentionBand: String, CaseIterable, Sendable {
    case low
    case exhausted
}

/// One window the card shows now, with its limit's name and its badge band. The reset notification reads all of them:
/// it bands each window itself (`LimitNotificationRule.band(of:)`), and every one is evidence that a cycle has ended.
struct MenuBarAttentionWindow: Equatable, Sendable {
    let limit: MenuBarAttentionLimit
    let window: UsageWindow
    let band: MenuBarAttentionBand?
}

/// What the menu bar finch shows. The rule and its row numbers are the design's
/// (`docs/superpowers/specs/2026-12-12-icon-attention-design.md`, "The rule, in full").
enum MenuBarAttention: Equatable, Sendable {
    case plain
    case dimmed(missing: [ProviderID])
    case low([MenuBarAttentionLimit])
    case exhausted([MenuBarAttentionLimit])

    /// `states` must be the masked states `updateUI` publishes, and `active` the switched-on providers in Settings
    /// order. A provider not in `active` contributes nothing.
    static func evaluate(
        states: [ProviderID: ProviderState],
        active: [ProviderID],
        corePools: [ProviderID: QuotaPool],
        now: Date
    ) -> MenuBarAttention {
        var exhausted: [MenuBarAttentionLimit] = []
        var low: [MenuBarAttentionLimit] = []
        var missing: [ProviderID] = []

        for provider in uniqued(active) {
            // Row 0. A provider that has never given a reading does not dim the finch: a fresh install has all three
            // switched on, and a user of one would otherwise see a dimmed finch for good (Mark, 12 Dec 2026).
            guard let state = states[provider], state.lastSuccess != nil else { continue }
            let windows = countedWindows(state, corePool: corePools[provider], now: now)
            guard !windows.isEmpty else {
                missing.append(provider)
                continue
            }
            let corePool = corePools[provider]
            let snapshotPools = state.lastGood?.pools ?? []
            exhausted += sortedLimits(
                windows.filter(isExhausted), provider: provider, corePool: corePool, pools: snapshotPools
            )
            low += sortedLimits(windows.filter(isLow), provider: provider, corePool: corePool, pools: snapshotPools)
        }

        if !exhausted.isEmpty { return .exhausted(exhausted) }
        if !low.isEmpty { return .low(low) }
        if !missing.isEmpty { return .dimmed(missing: missing) }
        return .plain
    }

    /// Every window the card shows now, in the badge's order: providers as `active` lists them, then each provider's
    /// windows as `sortedLimits` orders their limits, ties by window id. `evaluate` keeps its own body, because plain
    /// and dimmed depend on providers with no window here (Codex plan review B1, 12 Dec 2026). The two share
    /// `countedWindows`, `isExhausted` and `isLow`.
    static func counted(
        states: [ProviderID: ProviderState],
        active: [ProviderID],
        corePools: [ProviderID: QuotaPool],
        now: Date
    ) -> [MenuBarAttentionWindow] {
        var result: [MenuBarAttentionWindow] = []
        for provider in uniqued(active) {
            guard let state = states[provider], state.lastSuccess != nil else { continue }
            let corePool = corePools[provider]
            let pools = state.lastGood?.pools ?? []
            let windows = countedWindows(state, corePool: corePool, now: now).map { window in
                MenuBarAttentionWindow(
                    limit: limit(for: window, provider: provider, corePool: corePool, pools: pools),
                    window: window,
                    band: isExhausted(window) ? .exhausted : isLow(window) ? .low : nil
                )
            }
            result += windows.sorted { lhs, rhs in
                if lhs.limit != rhs.limit { return limitOrder(lhs.limit, rhs.limit) }
                return lhs.window.id.rawValue < rhs.window.id.rawValue
            }
        }
        return result
    }

    private static func isExhausted(_ window: UsageWindow) -> Bool {
        UsageColorBand.isExhausted(window.used.used)
    }

    /// Low on a 5-hour window only. Low on any window badged the icon 41% of awake time in the replay of Mark's 40
    /// days, against 10.6% for this rule (`scratch/icon-attention-2026-12-12/replay-2026-12-12.txt`). Mark chose it on
    /// 12 Dec 2026. It also holds at 100%: `evaluate` badges Exhausted first, and `counted` asks `isExhausted` first.
    private static func isLow(_ window: UsageWindow) -> Bool {
        window.period == .session && UsageColorBand.of(percentage: window.used) == .danger
    }

    /// The earliest moment the state can change without a read, or nil. Only a moment that can change a provider's
    /// row counts: a future snapshot that can count at its `readAt`, and for a provider with counted windows, the
    /// end of its reading's life and each counted reset before that.
    static func nextChange(
        states: [ProviderID: ProviderState],
        active: [ProviderID],
        corePools: [ProviderID: QuotaPool],
        now: Date
    ) -> Date? {
        var candidates: [Date] = []
        for provider in uniqued(active) {
            guard let state = states[provider], state.lastSuccess != nil,
                  !state.status.isDiagnosticFailure,
                  let snapshot = state.lastGood else { continue }
            let corePool = corePools[provider]
            if snapshot.readAt > now {
                let canCount = snapshot.windows.contains { window in
                    isOnCard(window.pool, snapshot: snapshot, corePool: corePool)
                        && (window.resetsAt.map { $0 > snapshot.readAt } ?? true)
                }
                if canCount { candidates.append(snapshot.readAt) }
                continue
            }
            let windows = countedWindows(state, corePool: corePool, now: now)
            guard !windows.isEmpty else { continue }
            let expiry = snapshot.readAt.addingTimeInterval(Eligibility.maxStaleness)
            candidates.append(expiry)
            candidates += windows.compactMap(\.resetsAt).filter { $0 < expiry }
        }
        return candidates.filter { $0 > now }.min()
    }

    /// The windows the card would show for this provider now. Three gates, all the card's own: its failure block
    /// hides every window (`CoordinatorStatusItem.popoverProviders`, and Codex's plan review A1, 12 Dec 2026),
    /// `Eligibility` withdraws a stale or reset one, and a side pool has a row only when the snapshot's pool list is
    /// empty or names it.
    private static func countedWindows(_ state: ProviderState, corePool: QuotaPool?, now: Date) -> [UsageWindow] {
        guard !state.status.isDiagnosticFailure, let snapshot = state.lastGood else { return [] }
        return snapshot.windows.filter { window in
            Eligibility.isEligible(window: window, snapshotReadAt: snapshot.readAt, now: now)
                && isOnCard(window.pool, snapshot: snapshot, corePool: corePool)
        }
    }

    /// A decoder can store windows and pool names that do not match, and the cache restores that shape. The card then
    /// draws no row for the unnamed pool, so the icon must not badge it (Codex re-check N2, 12 Dec 2026). The core
    /// pool always has its rows. A provider without one gets the card's unmapped branch, which applies the same list
    /// to every pool (Codex stage review C3).
    private static func isOnCard(_ pool: QuotaPool, snapshot: ProviderSnapshot, corePool: QuotaPool?) -> Bool {
        if let corePool, pool == corePool { return true }
        return snapshot.pools.isEmpty || snapshot.pools.contains { $0.pool == pool }
    }

    private static func sortedLimits(
        _ windows: [UsageWindow],
        provider: ProviderID,
        corePool: QuotaPool?,
        pools: [QuotaPoolInfo]
    ) -> [MenuBarAttentionLimit] {
        let limits = windows.map { limit(for: $0, provider: provider, corePool: corePool, pools: pools) }
        return uniqued(limits).sorted(by: limitOrder)
    }

    private static func limit(
        for window: UsageWindow,
        provider: ProviderID,
        corePool: QuotaPool?,
        pools: [QuotaPoolInfo]
    ) -> MenuBarAttentionLimit {
        // With no pool list the card names a side pool by its raw id (`popoverProviders`). `isOnCard` keeps out a
        // side pool that a non-empty list leaves unnamed, so the fallback serves only the empty list.
        let info = window.pool == corePool ? nil
            : pools.first { $0.pool == window.pool } ?? QuotaPoolInfo(pool: window.pool, displayName: window.pool.rawValue)
        return MenuBarAttentionLimit(
            provider: provider,
            poolName: info.map { CoordinatorStatusItem.sidePoolDisplayName(provider: provider, info: $0) },
            period: window.period
        )
    }

    /// The snapshot's window order is the decoder's. Sort so one state always gives one label: core pool first, then
    /// side pools by name, the 5-hour window before the week.
    private static func limitOrder(_ lhs: MenuBarAttentionLimit, _ rhs: MenuBarAttentionLimit) -> Bool {
        if lhs.poolName != rhs.poolName {
            guard let left = lhs.poolName else { return true }
            guard let right = rhs.poolName else { return false }
            return left < right
        }
        return lhs.period == .session && rhs.period == .weekly
    }

    private static func uniqued<Element: Hashable>(_ elements: [Element]) -> [Element] {
        var seen = Set<Element>()
        return elements.filter { seen.insert($0).inserted }
    }
}
