import Foundation
import SwiftUI
import Charts
import UsageBarDomain
import UsageBarProviders

public struct HistoryChartPoint: Equatable, Identifiable {
    public let id: Int
    public let t: Date
    public let remaining: Double

    public init(id: Int, t: Date, remaining: Double) {
        self.id = id
        self.t = t
        self.remaining = remaining
    }
}

public struct HistoryChartRun: Equatable, Identifiable {
    public let id: String
    public let period: QuotaPeriod
    public let points: [HistoryChartPoint]

    public init(id: String, period: QuotaPeriod, points: [HistoryChartPoint]) {
        self.id = id
        self.period = period
        self.points = points
    }
}

public struct HistoryChartLines: Equatable, Sendable {
    public let lines: [HistoryLine]
    public let sessionHidden: Bool

    public init(lines: [HistoryLine], sessionHidden: Bool) {
        self.lines = lines
        self.sessionHidden = sessionHidden
    }
}

public enum HistoryPresentation {
    public static func runs(for line: HistoryLine) -> [HistoryChartRun] {
        var runs: [HistoryChartRun] = []
        for (segIdx, segment) in line.segments.enumerated() {
            var points: [HistoryChartPoint] = []
            for (ptIdx, pt) in segment.enumerated() {
                points.append(HistoryChartPoint(
                    id: ptIdx,
                    t: pt.t,
                    remaining: 100.0 - pt.used.used
                ))
            }
            runs.append(HistoryChartRun(
                id: "\(line.window.rawValue)#\(segIdx)",
                period: line.period,
                points: points
            ))
        }
        return runs
    }

    /// Session periods draw, and are explained, only at 24h (decision 12; window spec decision 7).
    public static func showsSessionPeriods(at span: HistorySpan) -> Bool { span == .day }

    // 24h is the only span where a 5-hour window is wide enough to read on the popover's chart: about 10 pt at
    // 7d and 2 pt at 30d (Mark's live check, 28 Sep). Longer spans draw the weekly line and say where 5h is.
    public static func chartLines(for provider: ProviderHistory, span: HistorySpan) -> HistoryChartLines {
        let hidesSession = !showsSessionPeriods(at: span)
        return HistoryChartLines(
            lines: hidesSession ? provider.lines.filter { $0.period != .session } : provider.lines,
            sessionHidden: hidesSession && provider.lines.contains { $0.period == .session }
        )
    }

    public static let hiddenSessionLegendNote = "5h in 24h"
    public static let hiddenSessionAccessibilityNote = "5-hour detail is shown for 24 hours."

    // A run of one reading is still a reading, so it draws, but at about the line's weight rather than as a
    // marker: the 12 it replaced stood out as the boldest thing on a real week (Mark, 28 Sep).
    static let lonePointSymbolSize: CGFloat = 4

    public static let yAxisTicks: [Double] = [0, 50, 100]

    /// The off band's fill over `Color.secondary`. The Lead's first value, settled by the renders in both
    /// appearances (slice 2 plan, Task 6).
    static let offBandOpacity = 0.12

    public static func yAxisLabel(remaining: Double) -> String {
        guard let pct = try? Percentage(used: 100.0 - remaining) else { return "" }
        return CoordinatorStatusItem.formatRemainingPercentage(pct)
    }

    public static func axisLabel(for date: Date, span: HistorySpan, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        switch span {
        case .day:
            formatter.dateFormat = "HH:mm"
        case .week:
            formatter.dateFormat = "EEE"
        case .month:
            formatter.dateFormat = "d MMM"
        }
        return formatter.string(from: date)
    }

    @MainActor
    public static func accessibilityLabel(name: String, history: ProviderHistory, span: HistorySpan,
                                          spanStart: Date, timeZone: TimeZone = .current) -> String {
        accessibilityLabel(name: name, history: history, span: span, chartLines: chartLines(for: history, span: span),
                           spanStart: spanStart, timeZone: timeZone)
    }

    /// One stretch, begun before the span and still open. Stretches are disjoint, so it is the only one.
    static func isOffWholeSpan(_ provider: ProviderHistory, spanStart: Date) -> Bool {
        provider.offStretches.count == 1 && provider.offStretches[0].from == spanStart
            && provider.offStretches[0].until == nil
    }

    /// The line for a provider with no line to draw. The band shows where it was off.
    public static func noDataText(for provider: ProviderHistory, span: HistorySpan, spanStart: Date) -> String {
        if isOffWholeSpan(provider, spanStart: spanStart) { return "Off for " + span.phrase }
        // A read can succeed and leave nothing to draw: every main limit was withheld, or was past its reset.
        let hasReading = provider.events.contains {
            if case .reading = $0.kind { return true }
            return false
        }
        return (hasReading ? "No percentages " : "No readings ")
            + (provider.offStretches.isEmpty ? "in " + span.phrase : "while on")
    }

    @MainActor
    static func accessibilityLabel(
        name: String,
        history: ProviderHistory,
        span: HistorySpan,
        chartLines: HistoryChartLines,
        spanStart: Date,
        timeZone: TimeZone = .current
    ) -> String {
        if isOffWholeSpan(history, spanStart: spanStart) {
            return "\(name), off for \(span.phrase)." + failureSentence(history)
        }
        var offSentence = ""
        if let last = history.offStretches.last {
            offSentence = last.until == nil
                ? " " + HistoryWindowPresentation.explanationText(.off(from: last.from, until: nil), provider: history.provider,
                                                                  name: name, span: span, timeZone: timeZone,
                                                                  spanStart: spanStart) + "."
                : " Off for part of \(span.phrase)."
        }
        return baseAccessibilityLabel(name: name, history: history, span: span, chartLines: chartLines,
                                      spanStart: spanStart) + offSentence
    }

    private static func failureSentence(_ history: ProviderHistory) -> String {
        switch history.failures.count {
        case 0: return ""
        case 1: return " 1 failed read."
        default: return " \(history.failures.count) failed reads."
        }
    }

    private static func baseAccessibilityLabel(
        name: String,
        history: ProviderHistory,
        span: HistorySpan,
        chartLines: HistoryChartLines,
        spanStart: Date
    ) -> String {
        let failureSummary = failureSentence(history)

        if !history.canChart {
            return "\(name), \(span.phrase). This version of Quota Finch cannot chart this provider.\(failureSummary)"
        }

        let hasData = chartLines.lines.contains { line in
            line.segments.contains { !$0.isEmpty }
        }
        let onlyHiddenSessionLines = chartLines.sessionHidden && chartLines.lines.isEmpty

        if !hasData && !onlyHiddenSessionLines {
            let noData = noDataText(for: history, span: span, spanStart: spanStart)
            return "\(name), \(noData.prefix(1).lowercased() + noData.dropFirst()).\(failureSummary)"
        }

        var text = "\(name), \(span.phrase)."
        for line in chartLines.lines {
            let allPoints = line.segments.flatMap { $0 }
            guard let lastPoint = allPoints.last,
                  let lowestPoint = allPoints.max(by: { $0.used.used < $1.used.used }) else {
                continue
            }
            // Spoken, so "more than" and "less than" in place of the axis's ">" and "<" (Fable P3-3, 10 Oct 2026).
            let latestStr = SingleProviderPopoverView.spokenPercentText(CoordinatorStatusItem.formatRemainingPercentage(lastPoint.used))
            let lowestStr = SingleProviderPopoverView.spokenPercentText(CoordinatorStatusItem.formatRemainingPercentage(lowestPoint.used))
            text += " \(line.displayLabel): latest \(latestStr), lowest \(lowestStr)."
        }
        text += failureSummary
        if chartLines.sessionHidden {
            text += " \(Self.hiddenSessionAccessibilityNote)"
        }
        return text
    }

    public static func notes(for history: UsageHistory, locale: Locale = .current, timeZone: TimeZone = .current) -> [String] {
        var result: [String] = []
        if let recordingStartedAt = history.recordingStartedAt, recordingStartedAt > history.start {
            var format = Date.FormatStyle().day().month(.abbreviated).locale(locale)
            format.timeZone = timeZone
            let dateStr = recordingStartedAt.formatted(format)
            result.append("Recording since \(dateStr)")
        }
        if history.someHistoryUnreadable {
            result.append("Some history could not be read")
        }
        if history.switchNotRecorded {
            result.append("A switch was not recorded")
        }
        return result
    }
}

struct LegendStrokeSample: View {
    let period: QuotaPeriod

    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: 7))
            path.addLine(to: CGPoint(x: 14, y: 7))
        }
        .stroke(
            Color.primary,
            style: period == .weekly ? StrokeStyle(lineWidth: 1.5, dash: [4, 3]) : StrokeStyle(lineWidth: 1.5)
        )
        .frame(width: 14, height: 14)
    }
}

public struct HistoryLegend: View {
    public let chartLines: HistoryChartLines

    public init(chartLines: HistoryChartLines) {
        self.chartLines = chartLines
    }

    public var body: some View {
        HStack(spacing: 12) {
            ForEach(chartLines.lines, id: \.window) { line in
                HStack(spacing: 4) {
                    LegendStrokeSample(period: line.period)
                    Text(line.displayLabel)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }
            if chartLines.sessionHidden {
                Text(HistoryPresentation.hiddenSessionLegendNote)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
        }
    }
}

public struct HistoryChart: View {
    public let provider: ProviderHistory
    public let chartLines: HistoryChartLines
    public let history: UsageHistory
    public let name: String
    public let height: CGFloat?
    public var hover: Binding<Date?>? = nil

    public init(
        provider: ProviderHistory,
        chartLines: HistoryChartLines,
        history: UsageHistory,
        name: String,
        height: CGFloat?,
        hover: Binding<Date?>? = nil
    ) {
        self.provider = provider
        self.chartLines = chartLines
        self.history = history
        self.name = name
        self.height = height
        self.hover = hover
    }

    public var body: some View {
        let ruleTime = HistoryWindowPresentation.hoverRuleTime(for: provider, hover: hover?.wrappedValue)
        let chart = Chart {
            // Off bands first, so the lines draw over them. The failure strip below 0 stays clear.
            ForEach(Array(provider.offStretches.enumerated()), id: \.offset) { _, stretch in
                RectangleMark(
                    xStart: .value("Time", stretch.from),
                    xEnd: .value("Time", stretch.until ?? history.end),
                    yStart: .value("Left", 0),
                    yEnd: .value("Left", 100)
                )
                .foregroundStyle(Color.secondary.opacity(HistoryPresentation.offBandOpacity))
            }
            ForEach(chartLines.lines, id: \.window) { line in
                ForEach(HistoryPresentation.runs(for: line)) { run in
                    ForEach(run.points) { point in
                        LineMark(
                            x: .value("Time", point.t),
                            y: .value("Left", point.remaining),
                            series: .value("Run", run.id)
                        )
                        .lineStyle(
                            run.period == .weekly
                                ? StrokeStyle(lineWidth: 1.5, dash: [4, 3])
                                : StrokeStyle(lineWidth: 1.5)
                        )
                        .foregroundStyle(Color.primary)
                    }
                    if run.points.count == 1, let only = run.points.first {
                        PointMark(x: .value("Time", only.t), y: .value("Left", only.remaining))
                            .symbolSize(HistoryPresentation.lonePointSymbolSize)
                            .foregroundStyle(Color.primary)
                    }
                }
            }
            ForEach(Array(provider.failures.enumerated()), id: \.offset) { _, failure in
                RectangleMark(
                    x: .value("Time", failure.t),
                    yStart: .value("Left", -9),
                    yEnd: .value("Left", -3),
                    width: .fixed(1.5)
                )
                .foregroundStyle(UsageColorBand.warning.color)
            }
            if let ruleTime {
                RuleMark(x: .value("Time", ruleTime))
                    .foregroundStyle(Color.secondary)
            }
        }
        .chartXScale(domain: history.start...history.end)
        .chartYScale(domain: -10...100)      // the band below 0 is the failure strip
        .chartYAxis {
            AxisMarks(position: .leading, values: HistoryPresentation.yAxisTicks) { value in
                AxisGridLine()
                AxisValueLabel {
                    Text(HistoryPresentation.yAxisLabel(remaining: value.as(Double.self) ?? 0))
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: xValues(history.span)) { value in
                AxisGridLine()
                AxisValueLabel {
                    let date = value.as(Date.self) ?? history.start
                    Text(HistoryPresentation.axisLabel(for: date, span: history.span, timeZone: .current))
                }
            }
        }
        .chartLegend(.hidden)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            HistoryPresentation.accessibilityLabel(name: name, history: provider, span: history.span, chartLines: chartLines,
                                                   spanStart: history.start)
        )
        .chartOverlay { proxy in
            if hover != nil {
                GeometryReader { geometry in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                guard let frame = proxy.plotFrame else {
                                    hover?.wrappedValue = nil
                                    return
                                }
                                let origin = geometry[frame].origin
                                hover?.wrappedValue = proxy.value(atX: location.x - origin.x, as: Date.self)
                            case .ended:
                                hover?.wrappedValue = nil
                            }
                        }
                }
            }
        }

        if let height {
            chart.frame(height: height)
        } else {
            chart
        }
    }

    private func xValues(_ span: HistorySpan) -> AxisMarkValues {
        switch span {
        case .day:
            return .stride(by: .hour, count: 6)
        case .week:
            return .stride(by: .day)
        case .month:
            return .stride(by: .day, count: 7)
        }
    }
}

public struct HistoryView: View {
    @ObservedObject public var model: CoordinatorStatusItem
    @ObservedObject public var history: HistoryLoader
    private let showAllLinesForProbe: Bool

    public init(model: CoordinatorStatusItem, history: HistoryLoader) {
        self.model = model
        self.history = history
        self.showAllLinesForProbe = false
    }

    init(model: CoordinatorStatusItem, history: HistoryLoader, showAllLinesForProbe: Bool) {
        self.model = model
        self.history = history
        self.showAllLinesForProbe = showAllLinesForProbe
    }

    func rowAction(provider: ProviderID, span: HistorySpan) {
        model.showHistoryWindow(provider: provider, span: span)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker(
                    "History span",
                    selection: Binding(
                        get: { history.span },
                        set: { history.selectSpan($0) }
                    )
                ) {
                    Text("24h").tag(HistorySpan.day)
                    Text("7d").tag(HistorySpan.week)
                    Text("30d").tag(HistorySpan.month)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)

                Spacer()

                Button {
                    model.showHistoryWindow(provider: nil, span: history.span)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                .buttonStyle(.borderless)
                .help("Open History window")
                .accessibilityLabel("Open History window")
            }

            switch history.state {
            case .loading:
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading history")
                    .padding(.vertical, 8)

            case .noHistory:
                Text("No history yet")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 8)

            case .unreadable:
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(UsageColorBand.warning.color)
                    Text("History could not be read")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary)
                }
                .padding(.vertical, 8)

            case .loaded(let h):
                loadedView(h)
            }
        }
    }

    @ViewBuilder
    private func loadedView(_ h: UsageHistory) -> some View {
        ForEach(HistoryPresentation.notes(for: h), id: \.self) { note in
            Text(note)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }

        ForEach(Array(h.providers.enumerated()), id: \.element.provider) { index, provider in
            if index > 0 {
                Divider().padding(.vertical, 10)
            }
            providerRow(provider, in: h)
                .contentShape(Rectangle())
                .onTapGesture {
                    rowAction(provider: provider.provider, span: h.span)
                }
                .help("Open in History window")
                .accessibilityAction(named: "Open in History window") {
                    rowAction(provider: provider.provider, span: h.span)
                }
        }
    }

    @ViewBuilder
    private func providerRow(_ provider: ProviderHistory, in h: UsageHistory) -> some View {
        let name = model.providerDisplayName(provider.provider)
        let chartLines = showAllLinesForProbe
            ? HistoryChartLines(lines: provider.lines, sessionHidden: false)
            : HistoryPresentation.chartLines(for: provider, span: h.span)
        // A row with no line still draws the chart when it has a failure mark or an off band to show (Codex F4 on
        // plan v1): without it an off stretch would vanish from the popover.
        let showsChart = !provider.failures.isEmpty || !provider.offStretches.isEmpty
        if !provider.canChart {
            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
                Text("This version of Quota Finch cannot chart this provider.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                if showsChart {
                    HistoryChart(provider: provider, chartLines: chartLines, history: h, name: name, height: 110)
                }
            }
        } else {
            let sessionOnlyHidden = chartLines.sessionHidden && chartLines.lines.isEmpty
            let hasData = chartLines.lines.contains { line in
                line.segments.contains { !$0.isEmpty }
            }
            if sessionOnlyHidden && !showsChart {
                // No failures means no chart to carry the spoken label, so the row carries it; without this,
                // VoiceOver heard only "5h in 24h" (Codex, slice 1.1 plan review F2, 28 Sep).
                HStack(alignment: .center) {
                    Text(name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary)
                    Spacer()
                    HistoryLegend(chartLines: chartLines)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    HistoryPresentation.accessibilityLabel(name: name, history: provider, span: h.span, chartLines: chartLines,
                                                           spanStart: h.start)
                )
            } else if sessionOnlyHidden {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center) {
                        Text(name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.primary)
                        Spacer()
                        HistoryLegend(chartLines: chartLines)
                    }
                    if showsChart {
                        HistoryChart(provider: provider, chartLines: chartLines, history: h, name: name, height: 110)
                    }
                }
            } else if !hasData {
                VStack(alignment: .leading, spacing: 4) {
                    Text(name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary)
                    Text(HistoryPresentation.noDataText(for: provider, span: h.span, spanStart: h.start))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    if chartLines.sessionHidden {
                        HistoryLegend(chartLines: chartLines)
                    }
                    if showsChart {
                        HistoryChart(provider: provider, chartLines: chartLines, history: h, name: name, height: 110)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center) {
                        Text(name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.primary)
                        Spacer()
                        HistoryLegend(chartLines: chartLines)
                    }

                    HistoryChart(provider: provider, chartLines: chartLines, history: h, name: name, height: 110)
                }
            }
        }
    }
}
