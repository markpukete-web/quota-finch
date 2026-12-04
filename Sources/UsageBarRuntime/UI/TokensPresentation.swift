import Darwin
import Foundation
import UsageBarDomain

/// The popover's Tokens view as text and numbers (tokens view plan, Task 7). Nothing here draws, so every string the
/// view shows is tested.
enum TokensPresentation {
    static let caption = "Tokens each local day, as the coding tools on this Mac logged them. Cache reads included. "
        + "Not claude.ai, the Claude app or other Macs."
    static let idleReadout = "Hover over a day to see its tokens by kind."
    static let loadingText = "Reading the tools' logs…"
    static let unwiredText = "Tokens are not available in this build."
    static let noLogsOnText = "No provider with logs on this Mac is on."

    /// Indexed by level. Mark's last 30 days reach every level (plan Task 7, "Levels").
    static let legend = ["None", "Under 30M", "30M–100M", "100M–300M", "300M or more"]

    /// The log's name, not the provider's: these are Claude Code's logs, not claude.ai's.
    static func logName(_ provider: ProviderID) -> String? {
        switch provider {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        default: nil
        }
    }

    /// What each reader counts and leaves out (Codex F10), so a total that differs from another tool's can be explained.
    static func help(_ provider: ProviderID) -> String? {
        switch provider {
        case .claude: "Each reply's usage, advisor calls included. A reply copied into another session counts once."
        case .codex: "Per-call records, and running totals in sessions before those records start. "
            + "Running-total changes after records start are left out."
        case .antigravity: "Each reply's own usage. Retried attempts listed beside a reply are left out."
        default: nil
        }
    }

    static func level(total: Int) -> Int {
        switch total {
        case 0: 0
        case ..<30_000_000: 1
        case ..<100_000_000: 2
        case ..<300_000_000: 3
        default: 4
        }
    }

    /// Three significant digits with K, M or B: 999, 1.23K, 412K, 12.7M, 1.55B. Rounded in integers, half up, before
    /// the unit is chosen, so 999,500 reads "1M" and never "1,000K".
    static func compact(_ value: Int) -> String {
        precondition(value >= 0, "token counts are never negative")
        guard value >= 1_000 else { return "\(value)" }
        var step = 1
        for _ in 0..<(String(value).count - 3) { step *= 10 }
        let rounded = (value + step / 2) / step * step
        let (unit, suffix) = rounded >= 1_000_000_000 ? (1e9, "B") : rounded >= 1_000_000 ? (1e6, "M") : (1e3, "K")
        return compactFormatter.string(from: NSNumber(value: Double(rounded) / unit))! + suffix
    }

    static func sums(_ days: [TokenDay]) -> String {
        "7 days \(compact(TokenDays.total(days, last: 7))) · 30 days \(compact(TokenDays.total(days, last: 30)))"
    }

    static func dayReadout(_ day: TokenDay, logName: String, calendar: Calendar) -> String {
        let counts = day.counts
        var text = "\(dayText(day, calendar: calendar)) · \(logName): \(compact(counts.total)) "
            + (counts.total == 1 ? "token" : "tokens")
        guard counts.total > 0 else { return text }
        text += " · \(compact(counts.input)) new input, \(compact(counts.cacheWrite)) cache write, "
            + "\(compact(counts.cacheRead)) cache read, \(compact(counts.output)) output"
        if counts.unsplit > 0 { text += ", \(compact(counts.unsplit)) of no stated kind" }
        return text
    }

    /// The notes under a log that was read: files left out, then tokens with no date.
    static func notes(_ log: TokenLog) -> [String] {
        var notes: [String] = []
        if !log.failures.isEmpty {
            let parts = TokenFailureKind.allCases.compactMap { kind -> String? in
                let count = log.failures.filter { $0.kind == kind }.count
                return count == 0 ? nil : "\(count) \(phrase(kind, count: count))"
            }
            notes.append(log.failures.count == 1
                ? "1 file could not be read: \(parts[0]). Its tokens are not counted."
                : "\(log.failures.count) files could not be read: \(parts.joined(separator: ", ")). Their tokens are not counted.")
        }
        if log.undatedTokens == 1 {
            notes.append("1 token has no date and is not shown.")
        } else if log.undatedTokens > 1 {
            notes.append("\(compact(log.undatedTokens)) tokens have no date and are not shown.")
        }
        return notes
    }

    /// What shows in place of the strip when a log was not read. Nil when it was.
    static func readText(_ read: TokenLogRead, logName: String) -> String? {
        switch read {
        case .read: nil
        case .noLogs: "No \(logName) logs on this Mac."
        case .unreadable(let errno): "Could not read the \(logName) log folder: \(String(cString: strerror(errno)))."
        case .tooManyCalls(let count):
            "The \(logName) logs hold more calls than the app can add up safely (\(compact(count))). Their tokens are not counted."
        case .changedWhileReading:
            "The \(logName) logs changed during each of 3 reads. Their tokens are not counted. Refresh to try again."
        }
    }

    static func dayText(_ day: TokenDay, calendar: Calendar) -> String {
        if day.isToday { return "Today so far" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "EEE d MMM"
        return formatter.string(from: day.start)
    }

    private static func phrase(_ kind: TokenFailureKind, count: Int) -> String {
        switch kind {
        case .unreadable: "could not be opened"
        case .unsafe: count == 1 ? "a link or another user's file" : "links or other users' files"
        case .unexpectedFormat: "in an unexpected format"
        case .tooLarge: "too large to decode"
        case .changedWhileReading: "changed while being read"
        case .database: count == 1 ? "with a database error" : "with database errors"
        }
    }

    private static let compactFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.numberStyle = .decimal
        formatter.usesSignificantDigits = true
        formatter.maximumSignificantDigits = 3
        return formatter
    }()
}
