import Foundation
import UsageBarDomain

/// Stores `ProviderSelection` and the per-provider "on since" cutoff in `UserDefaults`.
///
/// Every read is lenient in the same way: a missing key, a value of the wrong type or an unknown
/// provider id reads as absent, which gives the default (all on, registered order, no cutoffs).
/// Settings is hand-editable with `defaults write`, and a bad value must not stop the app reading.
public enum ProviderSelectionSetting {
    /// Array of provider id strings, the full order.
    public static let orderKey = "settings.providerOrder"
    /// Array of provider id strings. Polarity: **off**. An absent id is on.
    public static let offKey = "settings.providersOff"
    /// Dictionary of provider id to seconds since 1970: when the coordinator committed that provider's
    /// last On. A snapshot read before it is from before the off stretch and must not show as current.
    public static let onSinceKey = "settings.providerOnSince"
    /// Array of provider id strings: ticked on, but the coordinator has not yet committed the On, so
    /// no cutoff is stored for it. See `resolveLaunchCutoffs`.
    public static let onPendingKey = "settings.providersOnPending"
    /// Per-provider switch count for History's proof that the switch log is complete (v1.3 slice 2). Saved at the
    /// click, before `offKey`, so every persisted change comes after a saved number.
    public static let switchSeqKey = "settings.providerSwitchSeq"

    public static func read(_ defaults: UserDefaults, registered: [ProviderID]) -> ProviderSelection {
        .normalized(storedOrder: defaults.stringArray(forKey: orderKey),
                    storedOff: defaults.stringArray(forKey: offKey),
                    registered: registered)
    }

    public static func write(_ selection: ProviderSelection, to defaults: UserDefaults) {
        defaults.set(selection.order.map(\.rawValue), forKey: orderKey)
        defaults.set(selection.order.filter(selection.off.contains).map(\.rawValue), forKey: offKey)
    }

    public static func readOnSince(_ defaults: UserDefaults, registered: [ProviderID]) -> [ProviderID: Date] {
        guard let stored = defaults.dictionary(forKey: onSinceKey) else { return [:] }
        var result: [ProviderID: Date] = [:]
        for id in registered {
            if let seconds = stored[id.rawValue] as? Double {
                result[id] = Date(timeIntervalSince1970: seconds)
            }
        }
        return result
    }

    public static func writeOnSince(_ onSince: [ProviderID: Date], to defaults: UserDefaults) {
        let stored = Dictionary(uniqueKeysWithValues: onSince.map { ($0.key.rawValue, $0.value.timeIntervalSince1970) })
        defaults.set(stored, forKey: onSinceKey)
    }

    public static func readSwitchSeq(_ defaults: UserDefaults, registered: [ProviderID]) -> [ProviderID: Int] {
        guard let stored = defaults.dictionary(forKey: switchSeqKey) else { return [:] }
        var result: [ProviderID: Int] = [:]
        for id in registered {
            if let count = stored[id.rawValue] as? Int { result[id] = count }
        }
        return result
    }

    public static func writeSwitchSeq(_ seq: [ProviderID: Int], to defaults: UserDefaults) {
        defaults.set(Dictionary(uniqueKeysWithValues: seq.map { ($0.key.rawValue, $0.value) }), forKey: switchSeqKey)
    }

    public static func readOnPending(_ defaults: UserDefaults, registered: [ProviderID]) -> Set<ProviderID> {
        let stored = Set(defaults.stringArray(forKey: onPendingKey) ?? [])
        return Set(registered.filter { stored.contains($0.rawValue) })
    }

    public static func writeOnPending(_ pending: Set<ProviderID>, to defaults: UserDefaults) {
        defaults.set(pending.map(\.rawValue).sorted(), forKey: onPendingKey)
    }

    /// Called once at launch, before the coordinator starts. A pending marker means the app stopped
    /// between the tick and the coordinator's On commit, so that provider's cutoff was never stored.
    /// Every snapshot on disk is older than this launch, so `now` is a safe cutoff for it
    /// (Codex round-2 plan recheck, R1, 4 Nov 2026). Writes both keys and returns the cutoff map.
    public static func resolveLaunchCutoffs(_ defaults: UserDefaults, registered: [ProviderID], now: Date) -> [ProviderID: Date] {
        var onSince = readOnSince(defaults, registered: registered)
        for id in readOnPending(defaults, registered: registered) {
            onSince[id] = now
        }
        writeOnSince(onSince, to: defaults)
        writeOnPending([], to: defaults)
        return onSince
    }
}
