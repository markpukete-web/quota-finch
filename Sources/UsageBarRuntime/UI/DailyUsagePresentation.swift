import Foundation
import UsageBarDomain

public enum DaysLegendSample: Equatable, Sendable {
    case level(Int)
    case notAFullDay
    case off
}

public struct DaysLegendEntry: Equatable, Sendable {
    public let sample: DaysLegendSample
    public let text: String

    public init(sample: DaysLegendSample, text: String) {
        self.sample = sample
        self.text = text
    }
}

/// View-neutral presentation helpers for the weekly daily-use heatmap (labels, colour levels, legend, weeks grid).
@MainActor
public enum DailyUsagePresentation {
    public static let legend: [DaysLegendEntry] = [
        DaysLegendEntry(sample: .level(0), text: "0%"),
        DaysLegendEntry(sample: .level(1), text: "Under 7%"),
        DaysLegendEntry(sample: .level(2), text: "7–14%"),
        DaysLegendEntry(sample: .level(3), text: "14–29%"),
        DaysLegendEntry(sample: .level(4), text: "29% or more"),
        DaysLegendEntry(sample: .notAFullDay, text: "Not a full day of readings"),
        DaysLegendEntry(sample: .off, text: "Off")
    ]

    public static let caption =
        "Share of each weekly allowance used each local day, from the rises the app read. An even day is 14%: a week's allowance spread over 7 days."

    public static let idleReadout = "Hover over a day to see how much of the week it used."

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE d MMM"
        return formatter
    }()

    /// Maps a day's usage kind to its heatmap colour level (0...4), or `nil` for non-full / non-used days.
    public static func level(for kind: DayUseKind) -> Int? {
        guard case .used(let amount) = kind else { return nil }
        return level(percent: amount.percent)
    }

    /// A used day's colour level. Every percent gets one of 0...4, so a caller never needs a fallback level that would
    /// draw a bug as an ordinary day (Codex CC-2, 13 Nov).
    public static func level(percent: Double) -> Int {
        if percent == 0 { return 0 }
        if percent < 100.0 / 14.0 { return 1 }
        if percent < 100.0 / 7.0 { return 2 }
        if percent < 200.0 / 7.0 { return 3 }
        return 4
    }

    public static func percentText(_ percent: Double) -> String {
        if percent > 0 && percent < 0.5 { return "under 1%" }
        return "\(Int(percent.rounded()))%"
    }

    public static func dayText(_ day: DayUse, calendar: Calendar) -> String {
        if day.isToday { return "Today so far" }
        dayFormatter.timeZone = calendar.timeZone
        return dayFormatter.string(from: day.start)
    }

    public static func cellText(
        _ day: DayUse,
        window: WindowDays,
        providerName: String,
        calendar: Calendar
    ) -> String {
        let prefix = dayText(day, calendar: calendar)
        switch day.kind {
        case .used(let amount):
            return "\(prefix) · \(window.displayLabel): \(percentText(amount.percent)) of the week used"
                + notesSuffix(for: amount)
        case .startsMidDay(let firstReading, let amount):
            let start = CoordinatorStatusItem.shortTime(firstReading, in: calendar.timeZone)
            return "\(prefix) · \(window.displayLabel): readings start at \(start) · \(percentText(amount.percent)) of the week used since then"
                + notesSuffix(for: amount)
        case .noReadings:
            return "\(prefix) · \(window.displayLabel): no readings"
        case .off:
            return "\(prefix) · \(providerName) was off all day"
        }
    }

    public static func emptyText(providerName: String) -> String {
        "\(providerName) has no weekly allowance readings in the last 30 days."
    }

    public static func weekdaySymbols(calendar: Calendar) -> [String] {
        let symbols = calendar.veryShortWeekdaySymbols
        guard !symbols.isEmpty else { return [] }
        let shift = ((calendar.firstWeekday - 1) % symbols.count + symbols.count) % symbols.count
        return Array(symbols[shift...] + symbols[..<shift])
    }

    public static func weeks(_ days: [DayUse], calendar: Calendar) -> [[DayUse?]] {
        guard !days.isEmpty else { return [] }
        let firstWeekdayColIndex = calendar.component(.weekday, from: days[0].start) - 1
        let leadPad = ((firstWeekdayColIndex - (calendar.firstWeekday - 1)) % 7 + 7) % 7
        var cells: [DayUse?] = Array(repeating: nil, count: leadPad) + days.map { Optional.some($0) }
        let remainder = cells.count % 7
        if remainder != 0 {
            cells.append(contentsOf: Array(repeating: nil, count: 7 - remainder))
        }
        return stride(from: 0, to: cells.count, by: 7).map { Array(cells[$0..<($0 + 7)]) }
    }

    private static func notesSuffix(for amount: DayAmount) -> String {
        var notes = ""
        if amount.doubtful > 0 {
            notes += " · \(percentText(amount.doubtful)) of it rose back after a drop that the app did not count as a reset, so it may not be new use"
        }
        if amount.unplaced > 0 {
            notes += " · the reading rose \(percentText(amount.unplaced)) across a gap from an earlier day, not counted"
        }
        return notes
    }
}
