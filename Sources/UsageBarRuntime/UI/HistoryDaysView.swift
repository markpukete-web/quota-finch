import SwiftUI
import UsageBarDomain

/// The History window's Days choice: one month-style grid per weekly allowance, a square per local day
/// (usage heatmap plan, Task 4). Days are computed once per loaded History by the caller and passed in, and the hover
/// lives here, so moving the pointer never recomputes them.
struct HistoryDaysView: View {
    let windows: [WindowDays]
    let providerName: String
    let calendar: Calendar
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered: DayKey?

    /// The square under the pointer: which grid, which day.
    private struct DayKey: Hashable {
        let window: WindowID
        let start: Date
    }

    init(windows: [WindowDays], providerName: String, calendar: Calendar, initialHover: Date? = nil) {
        self.windows = windows
        self.providerName = providerName
        self.calendar = calendar
        // A probe render passes a time, to show one day's readout; it picks that day in the first grid.
        let first = initialHover.flatMap { t in windows.first.map { (t, $0) } }
        self._hovered = State(initialValue: first.map { t, w in
            DayKey(window: w.window, start: calendar.startOfDay(for: t))
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // No `.fixedSize(vertical:)` on the texts here: inside the History window it made this column about
            // 2,100 pt tall, and the probe drew it blank (13 Nov).
            Text(DailyUsagePresentation.caption)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            legend
            if windows.isEmpty {
                Text(DailyUsagePresentation.emptyText(providerName: providerName))
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            } else {
                // The readout sits straight under the grids, and they scroll only when the window is too short for
                // them. A scroll view on its own takes every spare point and left the readout at the window's foot.
                ViewThatFits(in: .vertical) {
                    grids
                    ScrollView { grids }
                }
                Text(readout)
                    .font(.system(size: 13).monospacedDigit())
                    .textSelection(.enabled)
            }
        }
    }

    private var grids: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(windows, id: \.window) { grid($0) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // Two rows so the key fits the detail column's 460 pt minimum: the five levels, then the two states without one.
    private var legend: some View {
        let entries = DailyUsagePresentation.legend
        return VStack(alignment: .leading, spacing: 4) {
            legendRow(entries.filter { if case .level = $0.sample { return true } else { return false } })
            legendRow(entries.filter { if case .level = $0.sample { return false } else { return true } })
        }
    }

    private func legendRow(_ entries: [DaysLegendEntry]) -> some View {
        HStack(spacing: 12) {
            ForEach(entries, id: \.text) { entry in
                HStack(spacing: 4) {
                    sample(entry.sample, side: 11)
                    Text(entry.text)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private func grid(_ window: WindowDays) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(window.displayLabel)
                .font(.system(size: 12, weight: .semibold))
            HStack(spacing: Self.gap) {
                ForEach(Array(DailyUsagePresentation.weekdaySymbols(calendar: calendar).enumerated()), id: \.offset) { _, symbol in
                    Text(symbol)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .frame(width: Self.side)
                }
            }
            .accessibilityHidden(true)
            ForEach(Array(DailyUsagePresentation.weeks(window.days, calendar: calendar).enumerated()), id: \.offset) { _, week in
                HStack(spacing: Self.gap) {
                    ForEach(Array(week.enumerated()), id: \.offset) { _, day in
                        if let day {
                            cell(day, window: window)
                        } else {
                            Color.clear.frame(width: Self.side, height: Self.side)
                        }
                    }
                }
            }
        }
    }

    private func cell(_ day: DayUse, window: WindowDays) -> some View {
        let key = DayKey(window: window.window, start: day.start)
        let level = DailyUsagePresentation.level(for: day.kind)
        return ZStack {
            sample(Self.sample(for: day.kind), side: Self.side)
            Text("\(calendar.component(.day, from: day.start))")
                .font(.system(size: 11).monospacedDigit())
                .foregroundColor(level.map { textColor(level: $0) } ?? .secondary)
            if day.isToday {
                RoundedRectangle(cornerRadius: Self.corner)
                    .strokeBorder(Color.primary, lineWidth: 1.5)
            }
        }
        .frame(width: Self.side, height: Self.side)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside {
                hovered = key
            } else if hovered == key {
                hovered = nil
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(DailyUsagePresentation.cellText(day, window: window, providerName: providerName, calendar: calendar))
    }

    private var readout: String {
        guard let hovered,
              let window = windows.first(where: { $0.window == hovered.window }),
              let day = window.days.first(where: { $0.start == hovered.start })
        else { return DailyUsagePresentation.idleReadout }
        return DailyUsagePresentation.cellText(day, window: window, providerName: providerName, calendar: calendar)
    }

    private static func sample(for kind: DayUseKind) -> DaysLegendSample {
        switch kind {
        case .used(let amount): return .level(DailyUsagePresentation.level(percent: amount.percent))
        case .startsMidDay, .noReadings: return .notAFullDay
        case .off: return .off
        }
    }

    // One drawing for a square and for its legend sample, so the key cannot drift from the grid.
    // The frame wraps every case: a bare filled shape takes all the space offered, and in the legend row that was
    // the whole column (the first Days render, 13 Nov).
    private func sample(_ sample: DaysLegendSample, side: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: side > 12 ? Self.corner : 2)
        return Group {
            switch sample {
            case .level(let level):
                shape.fill(fill(level: level))
            case .notAFullDay:
                shape
                    .strokeBorder(Color.secondary.opacity(0.6), lineWidth: 1)
                    .overlay(
                        Path { path in
                            path.move(to: CGPoint(x: side * 0.2, y: side * 0.8))
                            path.addLine(to: CGPoint(x: side * 0.8, y: side * 0.2))
                        }
                        .stroke(Color.secondary.opacity(0.6), lineWidth: 1)
                    )
            case .off:
                shape.fill(Color.secondary.opacity(HistoryPresentation.offBandOpacity))
            }
        }
        .frame(width: side, height: side)
    }

    // The dataviz skill's validated blue ramp, flipped in dark so level 0 recedes into the surface in both
    // (scratch/usage-heatmap-2026-11-13/DAYS-COLOURS.md). Fixed values, not the accent: a graphite accent would
    // turn the levels grey, the colour Off already uses.
    static let lightRamp: [UInt32] = [0xcde2fb, 0x86b6ef, 0x3987e5, 0x1c5cab, 0x0d366b]
    static let darkRamp: [UInt32] = [0x0d366b, 0x1c5cab, 0x3987e5, 0x86b6ef, 0xcde2fb]

    private func fill(level: Int) -> Color {
        let ramp = colorScheme == .dark ? Self.darkRamp : Self.lightRamp
        // No clamp: levels come only from `DailyUsagePresentation.level(percent:)` and the legend, both 0...4. A level
        // outside that range is a bug, and it should stop here rather than draw as an ordinary day (Codex CC-2).
        return Self.color(ramp[level])
    }

    // Picked by APCA against each fill: every pair scores 60 or more (DAYS-COLOURS.md).
    private func textColor(level: Int) -> Color {
        let lightText = colorScheme == .dark ? level <= 2 : level >= 2
        return lightText ? .white : Self.color(0x1d1d1f)
    }

    static func color(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }

    private static let side: CGFloat = 30
    private static let gap: CGFloat = 4
    private static let corner: CGFloat = 4
}
