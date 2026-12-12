import Foundation
import UsageBarDomain

/// What a told notification is stored under: one per provider, window and band, so Low and Exhausted on one window are
/// told apart (Mark's default 5, 12 Dec 2026) and two providers never share a record (Codex plan review A7).
struct LimitNotificationKey: Hashable, Sendable {
    let provider: ProviderID
    let window: WindowID
    let band: MenuBarAttentionBand
}

/// The reset time stored when a band was told, and the used percentage at that moment.
struct LimitNotificationRecord: Equatable, Sendable {
    let reset: Date
    let used: Double
}

struct LimitNotificationDecision: Equatable, Sendable {
    /// The windows to tell now, in `MenuBarAttention.counted`'s order, each at the notification's band (`band(of:)`).
    /// For a weekly window at Low that band differs from the badge's, which is nil.
    let tell: [MenuBarAttentionWindow]
    /// The whole record set after this decision, to be written once.
    let records: [LimitNotificationKey: LimitNotificationRecord]
}

/// Tells each limit once per reset cycle (plan `docs/superpowers/plans/2026-12-12-reset-notification.md`, "The rule").
/// It is the Swift form of `step` in `scratch/reset-notification-2026-12-12/rule_d.py`, applied to each window.
enum LimitNotificationRule {
    /// A record ends this long past its stored reset, and a reset more than this much later is a new cycle. Inside one
    /// cycle the reset moved by at most 2.0 s on every window in Mark's 40 days. Across a reset it moved 59 minutes or
    /// more (`reset-moves.out`, `excluded-edges.out`). A correction above 5 minutes inside one cycle would tell twice.
    /// It was never seen.
    static let grace: TimeInterval = 300

    /// A fall this large from the used percentage at the tell ends the record. It is how a refilled budget shows when
    /// its reset time does not change: Claude's weekly windows on 13, 18 and 20 Nov 2026. No other fall of 30 points
    /// inside a cycle was seen (`excluded-edges.out`).
    static let drop: Double = 30

    /// A record is kept this long past its stored reset. Ending by time is computed, not a deletion, so a clock moved
    /// forward and back again finds the record still there (Codex plan review A10). That holds for a clock moved by
    /// less than this. A clock moved more than a day past the reset and then back can tell the cycle again (Codex stage
    /// review S4, accepted as a limit on 12 Dec 2026).
    static let keep: TimeInterval = 86_400

    /// Exhausted at 100% or more, else Low at 85% or more, on any window. The badge marks Low on 5-hour windows only,
    /// because it stays on screen until the reset. A notification comes once a cycle, so a weekly window at Low is told
    /// too (Mark, 12 Dec 2026, after the first install stayed silent with weekly limits at 86% and 97%).
    static func band(of window: UsageWindow) -> MenuBarAttentionBand? {
        if UsageColorBand.isExhausted(window.used.used) { return .exhausted }
        return UsageColorBand.of(percentage: window.used) == .danger ? .low : nil
    }

    static func decide(
        counted: [MenuBarAttentionWindow],
        records: [LimitNotificationKey: LimitNotificationRecord],
        now: Date
    ) -> LimitNotificationDecision {
        var records = records
        var tell: [MenuBarAttentionWindow] = []
        for entry in counted {
            let window = entry.window
            func key(_ band: MenuBarAttentionBand) -> LimitNotificationKey {
                LimitNotificationKey(provider: entry.limit.provider, window: window.id, band: band)
            }
            // The evidence comes first, from every counted reading, flagged or not.
            for band in MenuBarAttentionBand.allCases {
                guard let stored = records[key(band)] else { continue }
                let newReset = window.resetsAt.map { $0 > stored.reset.addingTimeInterval(grace) } ?? false
                if newReset || window.used.used <= stored.used - drop {
                    records[key(band)] = nil
                }
            }
            guard let band = Self.band(of: window), let reset = window.resetsAt, reset > now else { continue }
            if let live = records[key(band)], now < live.reset.addingTimeInterval(grace) { continue }
            // Low is never told while the cycle's Exhausted record is live. The rule writes Low with Exhausted, but PR #35
            // wrote a weekly Exhausted record alone, and a record set from then survives the upgrade (Codex PR #36 review).
            if band == .low, let exhausted = records[key(.exhausted)], now < exhausted.reset.addingTimeInterval(grace) {
                continue
            }
            tell.append(MenuBarAttentionWindow(limit: entry.limit, window: window, band: band))
            records[key(band)] = LimitNotificationRecord(reset: reset, used: window.used.used)
            // A jump from under 85% to 100% tells Exhausted only.
            if band == .exhausted {
                let low = records[key(.low)]
                if low.map({ now >= $0.reset.addingTimeInterval(grace) }) ?? true {
                    records[key(.low)] = LimitNotificationRecord(reset: reset, used: window.used.used)
                }
            }
        }
        records = records.filter { now < $0.value.reset.addingTimeInterval(keep) }
        return LimitNotificationDecision(tell: tell, records: records)
    }
}
