import Foundation
import UsageBarDomain

/// One account row under a card's bars: what the account holds beside its quota windows.
///
/// The rows each provider owns are a fixed list, not whatever the last reading held. A switch therefore stays in
/// Settings when its value is absent, so a row hidden while it showed can always be shown again. CodexBar builds
/// its list from the current reading and needs "(unavailable)" placeholders for that reason
/// (`ProviderUsageItemVisibility.swift:155-176` at `cf828de7a`; plan 2026-11-12-card-row-switches.md).
public enum CardRow: String, CaseIterable, Sendable {
    case freeResets
    case cloudCredit
    case purchasedCredit
    case credits

    /// Card order, which is `PopoverProviderViewModel.accountRows`' order. Checked against the readers on
    /// 12 Nov 2026: Codex sets free resets and credits, Claude sets free resets, cloud credit and usage credits,
    /// Antigravity sets none. A provider that starts reporting a field needs its row added here.
    public static func rows(for provider: ProviderID) -> [CardRow] {
        switch provider {
        case .claude: return [.freeResets, .cloudCredit, .purchasedCredit]
        case .codex: return [.freeResets, .credits]
        default: return []
        }
    }

    /// The card's and Settings' own label, so the switch names the row the way both windows do.
    @MainActor public var label: String {
        switch self {
        case .freeResets: return CoordinatorStatusItem.freeResetsLabel
        case .cloudCredit: return CoordinatorStatusItem.cloudCreditLabel
        case .purchasedCredit: return CoordinatorStatusItem.purchasedCreditLabel
        case .credits: return CoordinatorStatusItem.creditsLabel
        }
    }
}

/// Stores which card rows are hidden, per provider, in `UserDefaults`.
///
/// Polarity: **hidden**, so an absent entry is shown and a row or provider added later appears until someone hides
/// it. The read is lenient in the way `ProviderSelectionSetting` is: a bad value reads as absent and never stops the
/// app. It goes element by element, because `stringArray(forKey:)` drops the whole array for one bad element, and it
/// accepts only an exact `"<provider>.<row>"` the provider owns, so a hand edit is never coerced into another row.
public enum CardRowSetting {
    /// Array of `"<provider id>.<row id>"` strings, sorted, for example `"claude.cloudCredit"`.
    public static let key = "settings.cardRowsHidden"

    public static func read(_ defaults: UserDefaults, registered: [ProviderID]) -> [ProviderID: Set<CardRow>] {
        guard let stored = defaults.array(forKey: key) else { return [:] }
        var valid: [String: (ProviderID, CardRow)] = [:]
        for provider in registered {
            for row in CardRow.rows(for: provider) {
                valid[entry(provider, row)] = (provider, row)
            }
        }
        var hidden: [ProviderID: Set<CardRow>] = [:]
        for element in stored {
            guard let text = element as? String, let (provider, row) = valid[text] else { continue }
            hidden[provider, default: []].insert(row)
        }
        return hidden
    }

    public static func write(_ hidden: [ProviderID: Set<CardRow>], to defaults: UserDefaults) {
        let entries = hidden.flatMap { provider, rows in rows.map { entry(provider, $0) } }
        defaults.set(entries.sorted(), forKey: key)
    }

    private static func entry(_ provider: ProviderID, _ row: CardRow) -> String {
        "\(provider.rawValue).\(row.rawValue)"
    }
}
