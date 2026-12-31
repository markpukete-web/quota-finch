import Foundation
import UsageBarDomain

/// What the History window's toolbar picker shows: a chart span, or the Days grids. Days is not a `HistorySpan`,
/// because it draws from the 30-day span and the popover never offers it (usage heatmap plan, design call 1).
public enum HistoryWindowChoice: Hashable, Sendable {
    case span(HistorySpan)
    case days
}

@MainActor
public enum HistoryWindowPresentation {
    /// A Claude binary-missing failure in history, where the sample does not say which Claude source was reading.
    /// The live popover can say "Helper not found" or "CLI not found" because it passes the loaded source
    /// (`CoordinatorStatusItem.swift:1516-1521`); a recorded failure does not (Codex slice 2 review F4).
    public static let claudeBinaryMissingInHistory = "Helper or CLI not found"

    /// The window title following the selected provider, per window spec decision 9.
    public static func windowTitle(providerName: String?) -> String {
        if let providerName {
            return "History — " + providerName
        } else {
            return "History"
        }
    }

    /// The plain words for one failed read, from its outcome token.
    public static func failurePhrase(outcome: String, provider: ProviderID, name: String) -> String {
        switch outcome {
        case "transport":
            return CoordinatorStatusItem.readFailedTitle + ": could not reach " + name
        case "timedOut":
            return CoordinatorStatusItem.readFailedTitle + ": " + name + " did not answer in time"
        case "invalidPayload", "unsupportedPayload":
            return CoordinatorStatusItem.readFailedTitle + ": reply not understood"
        case "unknown":
            return CoordinatorStatusItem.readFailedTitle + ": unexpected error"
        case "authenticationRequired":
            return CoordinatorStatusItem.signInRequiredTitle
        case "rateLimited":
            return CoordinatorStatusItem.rateLimitedTitle
        case "unavailable:providerSpawnFailed":
            return CoordinatorStatusItem.couldNotStartTitle
        case "unavailable:providerBinaryMissing":
            if provider == .claude {
                return claudeBinaryMissingInHistory
            } else {
                return CoordinatorStatusItem.unavailabilityNoticeTitle(.providerBinaryMissing, claudeSource: nil)
            }
        case "unavailable:providerNotRunning":
            return CoordinatorStatusItem.unavailabilityNoticeTitle(.providerNotRunning, claudeSource: nil)
        case "unavailable:credentialMissing":
            return CoordinatorStatusItem.unavailabilityNoticeTitle(.credentialMissing, claudeSource: nil)
        case "unavailable:endpointNotFound":
            return CoordinatorStatusItem.unavailabilityNoticeTitle(.endpointNotFound, claudeSource: nil)
        case "unavailable:authorizationNeededNotAsked":
            return CoordinatorStatusItem.unavailabilityNoticeTitle(.authorizationNeededNotAsked, claudeSource: nil)
        case "unavailable:providerNotReady":
            return CoordinatorStatusItem.unavailabilityNoticeTitle(.providerNotReady, claudeSource: nil)
        case "unavailable:authorizationDeclined":
            return CoordinatorStatusItem.unavailabilityNoticeTitle(.authorizationDeclined, claudeSource: nil)
        case "unavailable:credentialUnreadable":
            return CoordinatorStatusItem.unavailabilityNoticeTitle(.credentialUnreadable, claudeSource: nil)
        default:
            return CoordinatorStatusItem.readFailedTitle
        }
    }

    /// "EEE d MMM HH:mm", en_US_POSIX, the zone set per call, beside `shortDayTime`
    /// (`CoordinatorStatusItem.swift:61-68`, `:88`) and for the same reasons: avoids rebuilding the
    /// formatter per call, updates immediately if the Mac changes time zone while running,
    /// and allows tests to pin the zone. Window spec decision 8.
    private static let datedTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE d MMM HH:mm"
        return formatter
    }()

    private static func formatTime(_ date: Date, span: HistorySpan, in timeZone: TimeZone) -> String {
        if span == .day {
            return CoordinatorStatusItem.shortDayTime(date, in: timeZone)
        }
        datedTimeFormatter.timeZone = timeZone
        return datedTimeFormatter.string(from: date)
    }

    private static func formatRange(from: Date, to: Date, span: HistorySpan, timeZone: TimeZone) -> String {
        if from == to {
            return formatTime(from, span: span, in: timeZone)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = formatTime(from, span: span, in: timeZone)
        let end: String
        if calendar.isDate(from, inSameDayAs: to) {
            end = CoordinatorStatusItem.shortTime(to, in: timeZone)
        } else {
            end = formatTime(to, span: span, in: timeZone)
        }
        return "\(start) – \(end)"
    }

    public static func explanationText(
        _ item: HistoryExplanation,
        provider: ProviderID,
        name: String,
        span: HistorySpan,
        timeZone: TimeZone,
        spanStart: Date
    ) -> String {
        switch item {
        case let .noReadings(from, until):
            if let until = until {
                return "No readings " + formatRange(from: from, to: until, span: span, timeZone: timeZone)
            } else {
                return "No readings since " + formatTime(from, span: span, in: timeZone)
            }
        case let .failures(outcome, count, from, to):
            let phrase = failurePhrase(outcome: outcome, provider: provider, name: name)
            if count == 1 && from == to {
                return phrase + " — " + formatTime(from, span: span, in: timeZone)
            } else {
                return phrase + " — \(count) reads, " + formatRange(from: from, to: to, span: span, timeZone: timeZone)
            }
        case let .cancelled(count, from, to):
            if count == 1 && from == to {
                return "Read cancelled — " + formatTime(from, span: span, in: timeZone)
            } else {
                return "Read cancelled — \(count) reads, " + formatRange(from: from, to: to, span: span, timeZone: timeZone)
            }
        case let .noActiveSession(from, to):
            return SingleProviderPopoverView.inactiveSessionTitle + " — " + formatRange(from: from, to: to, span: span, timeZone: timeZone)
        case let .windowAbsent(_, label, _, reason, from, to):
            switch reason {
            case .missing:
                return label + " not reported — " + formatRange(from: from, to: to, span: span, timeZone: timeZone)
            case .pastReset:
                return label + " resetting — " + formatRange(from: from, to: to, span: span, timeZone: timeZone)
            case .withheld(.weeklyLimitReached):
                return label + ": weekly limit reached — " + formatRange(from: from, to: to, span: span, timeZone: timeZone)
            case .withheld(.unavailable):
                return label + " unavailable — " + formatRange(from: from, to: to, span: span, timeZone: timeZone)
            }
        case let .off(from, until):
            // Stretches are clipped to the span, so `from == spanStart` means it began before the span and its
            // start is not a time to show (slice 2 plan, Global Constraints copy).
            let begunBeforeSpan = from == spanStart
            if let until {
                return begunBeforeSpan
                    ? "Off until " + formatTime(until, span: span, in: timeZone)
                    : "Off " + formatRange(from: from, to: until, span: span, timeZone: timeZone)
            } else {
                return begunBeforeSpan ? "Off for " + span.phrase : "Off since " + formatTime(from, span: span, in: timeZone)
            }
        }
    }

    /// The off stretch the readout describes: the one holding `hover`, or the open one at the span's end when
    /// `hover` is nil. `until` is outside the stretch. Needs no span end, which `readout` does not have.
    public static func offStretch(for provider: ProviderHistory, hover: Date?) -> ProviderOffStretch? {
        guard let hover else {
            return provider.offStretches.last.flatMap { $0.until == nil ? $0 : nil }
        }
        return provider.offStretches.first { stretch in
            stretch.from <= hover && stretch.until.map { hover < $0 } ?? true
        }
    }

    /// Where the hover rule draws: at the hover itself inside an off stretch, which has no event to snap to, else
    /// at the event the readout describes.
    public static func hoverRuleTime(for provider: ProviderHistory, hover: Date?) -> Date? {
        guard let hover else { return nil }
        if offStretch(for: provider, hover: hover) != nil { return hover }
        return readoutEvent(for: provider, hover: hover)?.t
    }

    /// The event the readout describes: nearest to `hover`, or the latest when `hover` is nil.
    public static func readoutEvent(for provider: ProviderHistory, hover: Date?) -> HistoryEvent? {
        guard !provider.events.isEmpty else { return nil }
        guard let hover = hover else { return provider.events.last }

        var bestEvent: HistoryEvent?
        var bestDistance: TimeInterval = .infinity

        for event in provider.events {
            let dist = abs(event.t.timeIntervalSince(hover))
            if let currentBest = bestEvent {
                if dist < bestDistance {
                    bestDistance = dist
                    bestEvent = event
                } else if dist == bestDistance {
                    if event.t > currentBest.t {
                        bestDistance = dist
                        bestEvent = event
                    } else if event.t == currentBest.t {
                        bestEvent = event
                    }
                }
            } else {
                bestEvent = event
                bestDistance = dist
            }
        }
        return bestEvent
    }

    public static func readout(
        for provider: ProviderHistory,
        name: String,
        span: HistorySpan,
        hover: Date?,
        timeZone: TimeZone,
        spanStart: Date
    ) -> String {
        if let stretch = offStretch(for: provider, hover: hover) {
            return explanationText(.off(from: stretch.from, until: stretch.until), provider: provider.provider,
                                   name: name, span: span, timeZone: timeZone, spanStart: spanStart)
        }
        guard let event = readoutEvent(for: provider, hover: hover) else {
            if !provider.canChart {
                return "This version of Quota Finch cannot chart this provider."
            }
            return HistoryPresentation.noDataText(for: provider, span: span, spanStart: spanStart)
        }

        let timeStr = formatTime(event.t, span: span, in: timeZone)
        switch event.kind {
        case let .reading(values):
            if values.isEmpty {
                return timeStr
            }
            var result = timeStr
            for val in values {
                result += " · \(val.label) \(CoordinatorStatusItem.formatRemainingPercentage(val.used))"
            }
            return result
        case let .failure(outcome):
            let phrase = failurePhrase(outcome: outcome, provider: provider.provider, name: name)
            return "\(timeStr) · \(phrase)"
        case .cancelled:
            return "\(timeStr) · Read cancelled"
        }
    }

    /// Under the list for a chartable provider: a break at a reset looks like any other (window spec decision 6).
    public static let resetBreakNote = "Lines also break at quota resets."

    /// The items the window lists at `span`: all of them where session periods show, else all but
    /// `.noActiveSession` and `.windowAbsent` items whose `period` is `.session` (window spec decision 7). Decided by
    /// `HistoryPresentation.showsSessionPeriods(at:)`, never by which lines exist (Codex consult, Q2).
    public static func visibleExplanations(for provider: ProviderHistory, span: HistorySpan) -> [HistoryExplanation] {
        if HistoryPresentation.showsSessionPeriods(at: span) {
            return provider.explanations
        }
        return provider.explanations.filter { explanation in
            switch explanation {
            case .noActiveSession:
                return false
            case let .windowAbsent(_, _, period, _, _, _):
                return period != .session
            default:
                return true
            }
        }
    }

    /// What the list says when `visibleExplanations` is empty. Never claims completeness it cannot show (Codex F5),
    /// and never vouches for items it left out (window spec decision 7).
    public static func emptyExplanationsText(for history: UsageHistory, provider: ProviderHistory) -> String {
        let baseText: String
        if history.someHistoryUnreadable {
            baseText = "No gaps or failures in the history that could be read"
        } else if let recStart = history.recordingStartedAt, recStart > history.start {
            baseText = "No gaps or failures since recording began"
        } else {
            baseText = "No gaps or failures in \(history.span.phrase)"
        }

        let visible = visibleExplanations(for: provider, span: history.span)
        if visible.count < provider.explanations.count {
            return baseText + ". " + HistoryPresentation.hiddenSessionAccessibilityNote
        }
        return baseText
    }

    /// Registered providers in the popover's order, then retained providers from a loaded state.
    public static func sidebar(registered: [ProviderID], state: HistoryState) -> [ProviderID] {
        var result = registered
        if case let .loaded(history) = state {
            for prov in history.providers {
                if !result.contains(prov.provider) {
                    result.append(prov.provider)
                }
            }
        }
        return result
    }

    /// The selection if it is in the sidebar, else the first entry, else nil.
    public static func effectiveSelection(_ selection: ProviderID?, in sidebar: [ProviderID]) -> ProviderID? {
        if let sel = selection, sidebar.contains(sel) {
            return sel
        }
        return sidebar.first
    }
}
