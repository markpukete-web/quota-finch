import Foundation
import UsageBarDomain

/// The reset notification's switch and the records of what it told, in `UserDefaults`, so a relaunch inside a cycle
/// stays quiet (plan `docs/superpowers/plans/2026-12-12-reset-notification.md`, "The build" step 4).
///
/// The read is lenient in the way `CardRowSetting` is: a bad value never stops the app. It goes entry by entry, so one
/// bad record drops only itself and never another window's.
enum LimitNotificationSetting {
    /// Bool. Absent, or not a Bool, means on (Mark's default 3, 12 Dec 2026).
    static let enabledKey = "settings.limitNotifications"

    /// Dictionary keyed `"<provider id>|<window id>|<band>"`, each value a dictionary of `reset` (seconds since 1970)
    /// and `used` (percent, 0 to 100), both `Double`. Ids are slugs, which never hold `|`. A used value out of range
    /// would stop the drop evidence from ever ending the record (Codex stage review S3). A corrupt reset time needs no
    /// bound: the next real reset drops usage by 30 points or more, and that ends the record.
    static let recordsKey = "settings.limitNotificationRecords"

    static func isEnabled(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults) {
        defaults.set(enabled, forKey: enabledKey)
    }

    static func readRecords(_ defaults: UserDefaults) -> [LimitNotificationKey: LimitNotificationRecord] {
        guard let stored = defaults.dictionary(forKey: recordsKey) else { return [:] }
        var records: [LimitNotificationKey: LimitNotificationRecord] = [:]
        for (text, value) in stored {
            guard let key = parse(text),
                  let fields = value as? [String: Any],
                  let reset = number(fields["reset"]),
                  let used = number(fields["used"]),
                  (try? Percentage(used: used)) != nil else { continue }
            records[key] = LimitNotificationRecord(reset: Date(timeIntervalSince1970: reset), used: used)
        }
        return records
    }

    static func writeRecords(_ records: [LimitNotificationKey: LimitNotificationRecord], to defaults: UserDefaults) {
        var stored: [String: [String: Double]] = [:]
        for (key, record) in records {
            stored[entry(key)] = ["reset": record.reset.timeIntervalSince1970, "used": record.used]
        }
        defaults.set(stored, forKey: recordsKey)
    }

    static func entry(_ key: LimitNotificationKey) -> String {
        "\(key.provider.rawValue)|\(key.window.rawValue)|\(key.band.rawValue)"
    }

    private static func parse(_ text: String) -> LimitNotificationKey? {
        let parts = text.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let provider = try? ProviderID(validating: parts[0]),
              let window = try? WindowID(validating: parts[1]),
              let band = MenuBarAttentionBand(rawValue: parts[2]) else { return nil }
        return LimitNotificationKey(provider: provider, window: window, band: band)
    }

    /// A finite number that is not a Bool. A property list bridges `true` to an `NSNumber`, which `as? Double` would
    /// read as 1.
    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }
}
