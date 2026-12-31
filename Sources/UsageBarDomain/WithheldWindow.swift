import Foundation

/// A limit the source named but marked as not available, so its percentage is not shown.
///
/// Antigravity marks such a bucket `disabled`, and its own Settings hide the number. CodexBar PR 5595 reports that it
/// does this to the 5h limit once the weekly limit of the same group is used up. This type has no percentage and no
/// reset, and it is kept out of `windows`, so the gauge, alerts and history lines cannot use a number the source
/// hides. Plan: `docs/superpowers/plans/2027-01-01-antigravity-disabled-bucket.md`.
public struct WithheldWindow: Hashable, Sendable, Codable {
    public enum Reason: String, Hashable, Sendable, Codable {
        /// A 5h limit whose own pool's weekly limit reads 100% used.
        case weeklyLimitReached
        /// Marked unavailable, with no cause the reply shows.
        case unavailable
    }

    public let id: WindowID
    public let pool: QuotaPool
    public let period: QuotaPeriod
    /// Presentation only, as on `UsageWindow`. Never an identity.
    public let displayLabel: String
    public let reason: Reason

    public init(id: WindowID, pool: QuotaPool, period: QuotaPeriod, displayLabel: String, reason: Reason) {
        self.id = id
        self.pool = pool
        self.period = period
        self.displayLabel = displayLabel
        self.reason = reason
    }

    /// Whether the reason no longer holds, because the week it blames has reset. `windows` are the ones the same reading
    /// reported. The card asks this for now and History for each sample's time, so both use one rule.
    public func isOutdated(byResetIn windows: [UsageWindow], at time: Date) -> Bool {
        reason == .weeklyLimitReached && windows.contains { window in
            window.pool == pool && window.period == .weekly && (window.resetsAt.map { $0 <= time } ?? false)
        }
    }

    /// The same form as `UsageWindow.compositeIdentity`, for SwiftUI rows.
    public var compositeIdentity: String {
        "\(pool.rawValue)/\(period.rawValue)/\(id.rawValue)"
    }
}
