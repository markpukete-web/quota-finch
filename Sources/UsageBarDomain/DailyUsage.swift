import Foundation

// Each local day's use of a weekly window, from the rises between readings the app recorded.
// The rules D1 to D4 are in docs/superpowers/plans/2026-11-13-usage-heatmap.md.
//
// Measured on 13 Nov 2026 over 41 days of real history, every weekly window together, by
// scratch/usage-heatmap-2026-11-13/measure-daily-rule.py --core. Pairs of readings: 28 resets,
// 17,854 rises, 1 drop of 1 point or more with no reset marked, and 1,591 drops under 1 point.
// Doubt: 48 points on 3 Claude days, 22 to 24 Oct (3 of 8, 27 of 27 and 18 of 18).
//
// Known limits:
// 1. The figures are rises the app read. Use it did not read is not counted. That includes use
//    before a line's first reading and use hidden inside a gap. A pair across a gap counts only the
//    rise between its two readings.
// 2. A drop under `noiseFloor` is noise. If a reset the provider does not mark hides behind one, the
//    use from that reset up to the old reading is missed. Within 5-minute readings that needs a burst
//    of use between two readings. Across a gap it can be any size (CODEX-PLAN-REVIEW.md, finding 3).
//    testResetTimeWobbleIsNotAReset pins this behaviour.
// 3. On Antigravity's main weekly window, D1 places 301.4 points on 41 days and leaves 2.2 unplaced.
//    Adding every rise from the previous reading gives 360.4. These are the totals of two rules, not
//    bounds on the true use. The difference is noise that bounces back, which D1 does not count twice.
// 4. Use in a pair that spans midnight inside one segment (at most 10 minutes) goes to the later day.

public struct DayAmount: Equatable, Sendable {
    /// Placed daily use (D2), in percentage points of the week's allowance; can exceed 100 on reset days.
    public let percent: Double
    /// Use across a segment break that D2 could not place on a single day; kept out of `percent`.
    public let unplaced: Double
    /// The portion of `percent` that climbed back toward `peak` after a non-reset drop (D1 doubt).
    public let doubtful: Double

    public init(percent: Double, unplaced: Double = 0, doubtful: Double = 0) {
        self.percent = percent
        self.unplaced = unplaced
        self.doubtful = doubtful
    }
}

public enum DayUseKind: Equatable, Sendable {
    case noReadings
    case off
    case startsMidDay(firstReading: Date, since: DayAmount)
    case used(DayAmount)
}

public struct DayUse: Equatable, Sendable {
    public let start: Date
    public let isToday: Bool
    public let kind: DayUseKind

    public init(start: Date, isToday: Bool, kind: DayUseKind) {
        self.start = start
        self.isToday = isToday
        self.kind = kind
    }
}

public struct WindowDays: Equatable, Sendable {
    public let window: WindowID
    public let displayLabel: String
    /// Contiguous local days, oldest first, never empty; the last element is today.
    public let days: [DayUse]

    public init(window: WindowID, displayLabel: String, days: [DayUse]) {
        self.window = window
        self.displayLabel = displayLabel
        self.days = days
    }
}

public enum DailyUsage {
    public static let noiseFloor: Double = 1.0
    public static let resetMoveThreshold: TimeInterval = 3600

    /// Returns the first local midnight included in the grid (D4).
    /// Drops a partial boundary day unless `rangeStart` is already at local midnight, clamped to today.
    public static func firstDay(rangeStart: Date, now: Date, calendar: Calendar) -> Date {
        let startMid = calendar.startOfDay(for: rangeStart)
        let candidate = (startMid == rangeStart)
            ? startMid
            : calendar.date(byAdding: .day, value: 1, to: startMid) ?? startMid
        let todayStart = calendar.startOfDay(for: now)
        return candidate > todayStart ? todayStart : candidate
    }

    /// Computes per-day usage for a single `.weekly` line, or `nil` for non-weekly lines.
    public static func windowDays(
        line: HistoryLine,
        offStretches: [ProviderOffStretch],
        rangeStart: Date,
        now: Date,
        calendar: Calendar
    ) -> WindowDays? {
        guard line.period == .weekly else { return nil }

        let dayStarts = makeDayStarts(rangeStart: rangeStart, now: now, calendar: calendar)
        let summary = summarizeLine(line, calendar: calendar)
        let todayStart = calendar.startOfDay(for: now)

        let days = dayStarts.map { dayStart -> DayUse in
            let isToday = (dayStart == todayStart)
            let stats = summary.byDay[dayStart]
            let kind: DayUseKind
            if let stats, stats.hasPoint {
                let amount = DayAmount(
                    percent: stats.percent,
                    unplaced: stats.unplaced,
                    doubtful: stats.doubtful
                )
                if let firstPoint = summary.firstPoint,
                   dayStart == summary.firstPointDay,
                   firstPoint.t > dayStart {
                    kind = .startsMidDay(firstReading: firstPoint.t, since: amount)
                } else {
                    kind = .used(amount)
                }
            } else if isCoveredOff(
                dayStart: dayStart,
                isToday: isToday,
                now: now,
                offStretches: offStretches,
                calendar: calendar
            ) {
                kind = .off
            } else {
                kind = .noReadings
            }
            return DayUse(start: dayStart, isToday: isToday, kind: kind)
        }

        return WindowDays(window: line.window, displayLabel: line.displayLabel, days: days)
    }

    /// Computes daily usage for all `.weekly` lines of a provider in line order.
    public static func providerDays(
        _ provider: ProviderHistory,
        history: UsageHistory,
        calendar: Calendar
    ) -> [WindowDays] {
        let rangeStart = max(history.start, history.recordingStartedAt ?? history.start)
        return provider.lines.compactMap { line in
            windowDays(
                line: line,
                offStretches: provider.offStretches,
                rangeStart: rangeStart,
                now: history.end,
                calendar: calendar
            )
        }
    }

    private struct DayAccumulator {
        var hasPoint = false
        var percent: Double = 0
        var unplaced: Double = 0
        var doubtful: Double = 0
    }

    private struct LineSummary {
        let firstPoint: HistoryPoint?
        let firstPointDay: Date?
        let byDay: [Date: DayAccumulator]
    }

    private static func makeDayStarts(rangeStart: Date, now: Date, calendar: Calendar) -> [Date] {
        let first = firstDay(rangeStart: rangeStart, now: now, calendar: calendar)
        let todayStart = calendar.startOfDay(for: now)
        var starts: [Date] = []
        var cursor = first
        while cursor <= todayStart {
            starts.append(cursor)
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor), next > cursor else {
                break
            }
            cursor = next
        }
        return starts
    }

    private static func summarizeLine(_ line: HistoryLine, calendar: Calendar) -> LineSummary {
        var flattened: [(point: HistoryPoint, segmentIndex: Int)] = []
        for (segmentIndex, segment) in line.segments.enumerated() where !segment.isEmpty {
            for point in segment {
                flattened.append((point: point, segmentIndex: segmentIndex))
            }
        }
        guard let first = flattened.first else {
            return LineSummary(firstPoint: nil, firstPointDay: nil, byDay: [:])
        }

        var byDay: [Date: DayAccumulator] = [:]
        let firstDayStart = calendar.startOfDay(for: first.point.t)
        byDay[firstDayStart, default: DayAccumulator()].hasPoint = true

        var base = first.point.used.used
        var peak = base

        for index in 1..<flattened.count {
            let prev = flattened[index - 1]
            let curr = flattened[index]
            let p = prev.point
            let c = curr.point
            let cUsed = c.used.used
            let dayStart = calendar.startOfDay(for: c.t)
            byDay[dayStart, default: DayAccumulator()].hasPoint = true

            let isReset: Bool
            switch (p.resetsAt, c.resetsAt) {
            case let (pReset?, cReset?):
                let resetMoved = cReset.timeIntervalSince(pReset) > resetMoveThreshold
                isReset = resetMoved && (cUsed < base || c.t >= pReset)
            case (.some, nil):
                // A dated window that comes back with no reset was refilled, so its old peak must not carry over
                // (Codex, 25 Nov 2026).
                isReset = true
            case (nil, _):
                // Untouched, then used or still untouched: nothing ended, so use counts from the previous value.
                isReset = false
            }

            let use: Double
            let doubt: Double
            if isReset {
                use = cUsed
                doubt = 0
                base = cUsed
                peak = cUsed
            } else if cUsed >= base {
                use = cUsed - base
                doubt = max(0, min(cUsed, peak) - base)
                base = cUsed
                peak = max(peak, cUsed)
            } else if base - cUsed >= noiseFloor {
                use = 0
                doubt = 0
                base = cUsed
            } else {
                use = 0
                doubt = 0
            }

            if prev.segmentIndex == curr.segmentIndex {
                byDay[dayStart, default: DayAccumulator()].percent += use
                byDay[dayStart, default: DayAccumulator()].doubtful += doubt
            } else {
                let since: Date
                if isReset, let pReset = p.resetsAt, p.t < pReset, pReset <= c.t {
                    since = pReset
                } else {
                    since = p.t
                }
                if calendar.isDate(since, inSameDayAs: c.t) {
                    byDay[dayStart, default: DayAccumulator()].percent += use
                    byDay[dayStart, default: DayAccumulator()].doubtful += doubt
                } else {
                    byDay[dayStart, default: DayAccumulator()].unplaced += use
                }
            }
        }

        return LineSummary(firstPoint: first.point, firstPointDay: firstDayStart, byDay: byDay)
    }

    private static func isCoveredOff(
        dayStart: Date,
        isToday: Bool,
        now: Date,
        offStretches: [ProviderOffStretch],
        calendar: Calendar
    ) -> Bool {
        let nextDayStart = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart
        let dayEnd = isToday ? now : nextDayStart
        guard dayEnd > dayStart else { return false }

        var cursor = dayStart
        for stretch in offStretches.sorted(by: { $0.from < $1.from }) {
            let until = stretch.until ?? now
            if until <= cursor { continue }
            if stretch.from > cursor { return false }
            cursor = max(cursor, until)
            if cursor >= dayEnd { return true }
        }
        return cursor >= dayEnd
    }
}
