import Foundation

/// How far back History looks. Raw values are stable identifiers, never shown.
public enum HistorySpan: String, CaseIterable, Sendable, Equatable {
    case day, week, month

    public var duration: TimeInterval {
        switch self {
        case .day: return 86_400
        case .week: return 7 * 86_400
        case .month: return 30 * 86_400
        }
    }

    /// The segment label.
    public var title: String {
        switch self {
        case .day: return "24h"
        case .week: return "7d"
        case .month: return "30d"
        }
    }

    /// For empty rows and VoiceOver: "the last 24 hours".
    public var phrase: String {
        switch self {
        case .day: return "the last 24 hours"
        case .week: return "the last 7 days"
        case .month: return "the last 30 days"
        }
    }
}

/// One recorded reading of one window. `used` is kept as recorded; the view draws its remaining share
/// (Mark's decision 10: History shows % left, like Quota).
public struct HistoryPoint: Equatable, Sendable {
    public let t: Date
    public let used: Percentage
    /// nil for an untouched window, which has not started.
    public let resetsAt: Date?

    public init(t: Date, used: Percentage, resetsAt: Date?) {
        self.t = t
        self.used = used
        self.resetsAt = resetsAt
    }
}

public struct HistoryLine: Equatable, Sendable {
    public let window: WindowID
    public let period: QuotaPeriod
    /// The latest `displayLabel` seen for this window in the span. Presentation only, never identity.
    public let displayLabel: String
    /// Runs of consecutive readings. A run ends at any read that did not produce this window's value, and at
    /// any spacing wider than the gap threshold. Every run has at least one point.
    public let segments: [[HistoryPoint]]

    public init(window: WindowID, period: QuotaPeriod, displayLabel: String, segments: [[HistoryPoint]]) {
        self.window = window
        self.period = period
        self.displayLabel = displayLabel
        self.segments = segments
    }
}

/// A read that ended in a failure outcome (see `UsageHistoryBuilder.treatment(ofOutcome:)`). The outcome token
/// is kept so slice 2's History window can say which kind of failure it was; the popover draws only the time.
public struct HistoryFailure: Equatable, Sendable {
    public let t: Date
    public let outcome: String

    public init(t: Date, outcome: String) {
        self.t = t
        self.outcome = outcome
    }
}

/// Why a core window drew no point in a successful read.
public enum WindowAbsence: Equatable, Sendable {
    case missing     // not in the snapshot
    case pastReset   // in the snapshot, but at or past its reset (slice 1 rule 4)
    case withheld(WithheldWindow.Reason)   // in the snapshot with no number: the source marked it unavailable
}

/// One break in a provider's history, for the History window's list. Every item describes what the sample files
/// recorded. None names a cause the files do not show: a stretch with no recorded read is not called sleep, and it
/// does not claim that no read was attempted (a parent cancellation or a failed append leaves no record,
/// `UsageCoordinator.swift:222-229`, `:364-368`; Codex slice 2 review F6).
public enum HistoryExplanation: Equatable, Sendable {
    /// No recorded read from `from` to `until`. `until == nil`: still none at the end of the span.
    case noReadings(from: Date, until: Date?)
    /// Consecutive failed reads with the same outcome token.
    case failures(outcome: String, count: Int, from: Date, to: Date)
    /// Consecutive reads the app cancelled itself. Not a provider failure, so no failure mark; listed because the
    /// line breaks there (Codex slice 2 review F2).
    case cancelled(count: Int, from: Date, to: Date)
    /// Consecutive successful reads with no session window in the core pool, for a provider whose descriptor says an
    /// absent session means "No active session" (`showsInactiveSessionWhenAbsent`), as Quota reads it
    /// (`CoordinatorStatusItem.makeDisplayRows`, the `.inactiveSession` row at `:1928-1929`; Codex slice 2 review F3). No `WindowID` is invented.
    case noActiveSession(from: Date, to: Date)
    /// Consecutive successful reads in which an observed core window drew no point.
    case windowAbsent(window: WindowID, label: String, period: QuotaPeriod, reason: WindowAbsence,
                      from: Date, to: Date)
    /// The provider was off, as the switch log proves (v1.3 Settings slice 2). `until == nil`: still off at the end
    /// of the span. Never a failure, and never "no readings".
    case off(from: Date, until: Date?)
}

/// One recorded read, whole, in recorded order: what the hover readout shows. Two reads can share a timestamp, so
/// the readout picks one whole event, never one value per line (Codex slice 2 review F1).
public struct HistoryEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case reading([HistoryEventValue])   // the drawable core windows, in line order
        case failure(outcome: String)
        case cancelled
    }
    public let t: Date
    public let kind: Kind

    public init(t: Date, kind: Kind) {
        self.t = t
        self.kind = kind
    }
}

public struct HistoryEventValue: Equatable, Sendable {
    public let window: WindowID
    public let label: String
    public let used: Percentage

    public init(window: WindowID, label: String, used: Percentage) {
        self.window = window
        self.label = label
        self.used = used
    }
}

public struct ProviderHistory: Equatable, Sendable {
    public let provider: ProviderID
    /// False when the provider appears only because the span holds its retained samples.
    public let isRegistered: Bool
    /// False when neither the registry nor `KnownProviders` says which of its pools lead. Such a provider keeps
    /// its row and its failure marks, but draws no lines: guessing "every pool" would draw side pools as core
    /// (Codex F4), and hiding the row would hide retained history (Codex confirmation F4).
    public let canChart: Bool
    public let lines: [HistoryLine]
    /// In time order. Equal times are kept: each is its own failed read.
    public let failures: [HistoryFailure]
    public let explanations: [HistoryExplanation]
    public let events: [HistoryEvent]
    /// The stretches the switch log proves this provider was off, sorted, disjoint and clipped to the span.
    public let offStretches: [ProviderOffStretch]
    public var hasData: Bool { !lines.isEmpty || !failures.isEmpty }

    public init(
        provider: ProviderID,
        isRegistered: Bool,
        canChart: Bool,
        lines: [HistoryLine],
        failures: [HistoryFailure],
        explanations: [HistoryExplanation] = [],
        events: [HistoryEvent] = [],
        offStretches: [ProviderOffStretch] = []
    ) {
        self.provider = provider
        self.isRegistered = isRegistered
        self.canChart = canChart
        self.lines = lines
        self.failures = failures
        self.explanations = explanations
        self.events = events
        self.offStretches = offStretches
    }
}

public struct UsageHistory: Equatable, Sendable {
    public let span: HistorySpan
    public let start: Date
    public let end: Date
    public let providers: [ProviderHistory]
    /// Set only when the oldest retained day file falls inside the span: the earliest sample time in it.
    public let recordingStartedAt: Date?
    public let someHistoryUnreadable: Bool
    /// The switch log read cleanly but left a click out: a failed append, or a quit before it (F3, Fable's diff
    /// review, 6 Nov 2026). Kept apart from `someHistoryUnreadable` because nothing failed to read.
    public let switchNotRecorded: Bool

    public init(
        span: HistorySpan,
        start: Date,
        end: Date,
        providers: [ProviderHistory],
        recordingStartedAt: Date?,
        someHistoryUnreadable: Bool,
        switchNotRecorded: Bool = false
    ) {
        self.span = span
        self.start = start
        self.end = end
        self.providers = providers
        self.recordingStartedAt = recordingStartedAt
        self.someHistoryUnreadable = someHistoryUnreadable
        self.switchNotRecorded = switchNotRecorded
    }
}

public enum HistoryState: Equatable, Sendable {
    case loading
    case noHistory
    case unreadable
    case loaded(UsageHistory)
}

public struct HistoryProviderInput: Equatable, Sendable {
    public let provider: ProviderID
    public let corePool: QuotaPool?
    public let pollInterval: TimeInterval
    public let sessionAbsentMeansInactive: Bool

    public init(
        provider: ProviderID,
        corePool: QuotaPool?,
        pollInterval: TimeInterval,
        sessionAbsentMeansInactive: Bool = false
    ) {
        self.provider = provider
        self.corePool = corePool
        self.pollInterval = pollInterval
        self.sessionAbsentMeansInactive = sessionAbsentMeansInactive
    }
}

public struct UsageHistoryRead: Equatable, Sendable {
    public enum Folder: Equatable, Sendable { case missing, unreadable, present }
    public let folder: Folder
    /// True when anything has ever been recorded: a valid sample was decoded from a file read for this span
    /// (inside or outside the span's time range), or a non-empty day file exists outside the span's days.
    /// A zero-byte or fragment-only file is not evidence of a recording (Codex F5).
    public let hasRecording: Bool
    /// Decoded, validated samples with `start <= t <= now`, in file order.
    public let samples: [UsageSample]
    public let recordingStartedAt: Date?
    public let skippedLines: Int
    public let unreadableFiles: Int

    public init(
        folder: Folder,
        hasRecording: Bool,
        samples: [UsageSample],
        recordingStartedAt: Date?,
        skippedLines: Int,
        unreadableFiles: Int
    ) {
        self.folder = folder
        self.hasRecording = hasRecording
        self.samples = samples
        self.recordingStartedAt = recordingStartedAt
        self.skippedLines = skippedLines
        self.unreadableFiles = unreadableFiles
    }
}

public protocol UsageHistoryReading: Sendable {
    /// Synchronous and non-throwing: every failure is carried in the result. Called off the main thread.
    func read(span: HistorySpan, now: Date) -> UsageHistoryRead
}

public enum HistoryOutcomeTreatment: Equatable, Sendable { case reading, ignored, failure }

public enum UsageHistoryBuilder {
    /// A window still draws while its reset is ahead. An untouched window has no reset: it has not started, so it
    /// has not ended either, and it draws at any time.
    static func hasNotEnded(_ window: UsageWindow, at t: Date) -> Bool {
        window.resetsAt.map { $0 > t } ?? true
    }

    public static func treatment(ofOutcome outcome: String) -> HistoryOutcomeTreatment {
        if outcome == UsageSample.liveOutcome {
            return .reading
        } else if outcome == "cancelled" {
            return .ignored
        } else {
            return .failure
        }
    }

    public static func state(
        read: UsageHistoryRead,
        span: HistorySpan,
        now: Date,
        registered: [HistoryProviderInput],
        known: [HistoryProviderInput],
        offStretches: [ProviderID: [ProviderOffStretch]] = [:],
        switchLogUnreadable: Bool = false,
        switchNotRecorded: Bool = false
    ) -> HistoryState {
        // With no samples to show, the switch log alone can load History (v1.3 slice 2 plan, Task 3 `state` table;
        // Codex F3). An unreadable switch log then has nothing beside it, so History is unreadable, not empty. A lost
        // click is not a read failure, so it loads with its note (Fable F3).
        func noSamples() -> HistoryState {
            if switchLogUnreadable { return .unreadable }
            guard offStretches.values.contains(where: { !$0.isEmpty }) || switchNotRecorded else { return .noHistory }
            return .loaded(build(samples: [], span: span, now: now, registered: registered, known: known,
                                 recordingStartedAt: nil, someHistoryUnreadable: false, offStretches: offStretches,
                                 switchNotRecorded: switchNotRecorded))
        }
        switch read.folder {
        case .missing:
            return noSamples()
        case .unreadable:
            // Kept even with valid stretches: History cannot say what the provider read while on (Lead's call).
            return .unreadable
        case .present:
            if read.samples.isEmpty {
                if read.skippedLines + read.unreadableFiles > 0 {
                    return .unreadable
                } else if !read.hasRecording {
                    return noSamples()
                } else {
                    let history = build(
                        samples: [],
                        span: span,
                        now: now,
                        registered: registered,
                        known: known,
                        recordingStartedAt: read.recordingStartedAt,
                        someHistoryUnreadable: false,
                        offStretches: offStretches,
                        switchLogUnreadable: switchLogUnreadable,
                        switchNotRecorded: switchNotRecorded
                    )
                    return .loaded(history)
                }
            } else {
                let someUnreadable = (read.skippedLines + read.unreadableFiles > 0)
                let history = build(
                    samples: read.samples,
                    span: span,
                    now: now,
                    registered: registered,
                    known: known,
                    recordingStartedAt: read.recordingStartedAt,
                    someHistoryUnreadable: someUnreadable,
                    offStretches: offStretches,
                    switchLogUnreadable: switchLogUnreadable,
                    switchNotRecorded: switchNotRecorded
                )
                return .loaded(history)
            }
        }
    }

    public static func build(
        samples: [UsageSample],
        span: HistorySpan,
        now: Date,
        registered: [HistoryProviderInput],
        known: [HistoryProviderInput],
        recordingStartedAt: Date?,
        someHistoryUnreadable: Bool,
        offStretches: [ProviderID: [ProviderOffStretch]] = [:],
        switchLogUnreadable: Bool = false,
        switchNotRecorded: Bool = false
    ) -> UsageHistory {
        let start = now.addingTimeInterval(-span.duration)
        let end = now

        let inSpanSamples = samples.filter { $0.t >= start && $0.t <= now }
        let sortedSamples = inSpanSamples.enumerated().sorted { lhs, rhs in
            if lhs.element.t != rhs.element.t {
                return lhs.element.t < rhs.element.t
            }
            return lhs.offset < rhs.offset
        }.map(\.element)

        var registeredMap: [ProviderID: HistoryProviderInput] = [:]
        for input in registered {
            registeredMap[input.provider] = input
        }

        var knownMap: [ProviderID: HistoryProviderInput] = [:]
        for input in known {
            knownMap[input.provider] = input
        }

        // Ordered provider list:
        // 1. Registered providers in given order
        // 2. Unregistered providers with at least one sample in span, sorted by raw ID
        var providerOrder: [ProviderID] = registered.map(\.provider)
        var seenUnregistered = Set<ProviderID>()
        for sample in sortedSamples {
            if registeredMap[sample.provider] == nil {
                seenUnregistered.insert(sample.provider)
            }
        }
        let sortedUnregistered = seenUnregistered.sorted { $0.rawValue < $1.rawValue }
        providerOrder.append(contentsOf: sortedUnregistered)

        var providersHistory: [ProviderHistory] = []

        for providerID in providerOrder {
            let isRegistered = registeredMap[providerID] != nil
            let canChart: Bool
            let corePool: QuotaPool?
            let pollInterval: TimeInterval
            let sessionAbsentMeansInactive: Bool

            if let regInput = registeredMap[providerID] {
                canChart = true
                corePool = regInput.corePool
                pollInterval = regInput.pollInterval
                sessionAbsentMeansInactive = regInput.sessionAbsentMeansInactive
            } else if let knownInput = knownMap[providerID] {
                canChart = true
                corePool = knownInput.corePool
                pollInterval = knownInput.pollInterval
                sessionAbsentMeansInactive = knownInput.sessionAbsentMeansInactive
            } else {
                canChart = false
                corePool = nil
                pollInterval = 300
                sessionAbsentMeansInactive = false
            }

            let providerSamples = sortedSamples.filter { $0.provider == providerID }
            // Sorted, disjoint, positive and clipped (`ProviderSwitchHistory.offStretches`).
            let offs = offStretches[providerID] ?? []
            let offExplanations = offs.map { HistoryExplanation.off(from: $0.from, until: $0.until) }

            if providerSamples.isEmpty {
                // No `noReadings` here, as before slice 2: only the off stretches.
                providersHistory.append(
                    ProviderHistory(
                        provider: providerID,
                        isRegistered: isRegistered,
                        canChart: canChart,
                        lines: [],
                        failures: [],
                        explanations: offExplanations.reversed(),
                        events: [],
                        offStretches: offs
                    )
                )
                continue
            }

            let threshold = 2 * pollInterval
            var rawExplanations: [HistoryExplanation] = offExplanations

            /// A gap with no reading, less the time the provider was off. Each remaining piece longer than the
            /// threshold is "no readings". With no stretches this emits the gap unchanged, as before slice 2.
            func appendNoReadings(from gapFrom: Date, to gapTo: Date, openAtEnd: Bool) {
                func piece(_ a: Date, _ b: Date, open: Bool) {
                    if b.timeIntervalSince(a) > threshold { rawExplanations.append(.noReadings(from: a, until: open ? nil : b)) }
                }
                var cursor = gapFrom
                for off in offs {
                    let offUntil = off.until ?? end
                    guard offUntil > cursor, off.from < gapTo else { continue }
                    if off.from > cursor { piece(cursor, off.from, open: false) }
                    cursor = max(cursor, offUntil)
                }
                if cursor < gapTo { piece(cursor, gapTo, open: openAtEnd) }
            }
            var events: [HistoryEvent] = []
            var failures: [HistoryFailure] = []

            // Rule 1: Leading gap
            let referenceStart = max(start, recordingStartedAt ?? start)
            let firstSample = providerSamples[0]
            if firstSample.t.timeIntervalSince(referenceStart) > threshold {
                appendNoReadings(from: referenceStart, to: firstSample.t, openAtEnd: false)
            }

            // Rule 1: Between consecutive samples
            for i in 1..<providerSamples.count {
                let prev = providerSamples[i - 1]
                let curr = providerSamples[i]
                if curr.t.timeIntervalSince(prev.t) > threshold {
                    appendNoReadings(from: prev.t, to: curr.t, openAtEnd: false)
                }
            }

            // Rule 1: Trailing gap
            let lastSample = providerSamples[providerSamples.count - 1]
            if end.timeIntervalSince(lastSample.t) > threshold {
                appendNoReadings(from: lastSample.t, to: end, openAtEnd: true)
            }

            // Slice 1 line building state (only when canChart)
            struct WindowTracker {
                var completedSegments: [[HistoryPoint]] = []
                var currentRun: [HistoryPoint] = []
                var lastPointResetsAt: Date?
                var latestPeriod: QuotaPeriod?
                var latestDisplayLabel: String?
            }
            var trackers: [WindowID: WindowTracker] = [:]

            // Rule 2 failure run state
            struct FailureRun {
                var outcome: String
                var count: Int
                var from: Date
                var to: Date
            }
            var currentFailureRun: FailureRun? = nil

            // Rule 3 cancelled run state
            struct CancelledRun {
                var count: Int
                var from: Date
                var to: Date
            }
            var currentCancelledRun: CancelledRun? = nil

            // Rule 4 noActiveSession state
            struct NoActiveSessionRun {
                var from: Date
                var to: Date
            }
            var currentNoActiveSessionRun: NoActiveSessionRun? = nil

            // Rule 5 window absent state
            struct WindowAbsentRun {
                var reason: WindowAbsence
                var from: Date
                var to: Date
            }
            var currentWindowAbsentRuns: [WindowID: WindowAbsentRun] = [:]

            // Rule 5 observed core windows
            var observedCoreWindows: [WindowID: (latestPeriod: QuotaPeriod, latestDisplayLabel: String)] = [:]
            if canChart {
                for s in providerSamples {
                    if treatment(ofOutcome: s.outcome) == .reading, let snap = s.snapshot {
                        for w in snap.windows {
                            if corePool == nil || w.pool == corePool {
                                observedCoreWindows[w.id] = (latestPeriod: w.period, latestDisplayLabel: w.displayLabel)
                            }
                        }
                        // A limit withheld for the whole span is still named in the list, with no line to draw.
                        for limit in snap.withheld ?? [] where corePool == nil || limit.pool == corePool {
                            observedCoreWindows[limit.id] = (latestPeriod: limit.period, latestDisplayLabel: limit.displayLabel)
                        }
                    }
                }
            }

            var prevSampleTime: Date? = nil

            for sample in providerSamples {
                let t = sample.t
                let isGapFromPrev = prevSampleTime.map { t.timeIntervalSince($0) > threshold } ?? false
                let outcomeTreatment = treatment(ofOutcome: sample.outcome)

                // Events (Rule 6)
                let eventKind: HistoryEvent.Kind
                switch outcomeTreatment {
                case .reading:
                    let windowsInSample = sample.snapshot?.windows ?? []
                    var drawableWindows: [UsageWindow] = []
                    if canChart {
                        for w in windowsInSample {
                            let poolMatches = (corePool == nil || w.pool == corePool)
                            if poolMatches && hasNotEnded(w, at: t) {
                                drawableWindows.append(w)
                            }
                        }
                        drawableWindows.sort { w1, w2 in
                            if w1.period != w2.period {
                                return w1.period == .session
                            }
                            return w1.id.rawValue < w2.id.rawValue
                        }
                    }
                    let eventValues = drawableWindows.map {
                        HistoryEventValue(window: $0.id, label: $0.displayLabel, used: $0.used)
                    }
                    eventKind = .reading(eventValues)
                case .failure:
                    eventKind = .failure(outcome: sample.outcome)
                case .ignored:
                    eventKind = .cancelled
                }

                events.append(HistoryEvent(t: t, kind: eventKind))

                // Rule 2: Failures
                if outcomeTreatment == .failure {
                    failures.append(HistoryFailure(t: t, outcome: sample.outcome))
                    let failureRunContinues = (currentFailureRun?.outcome == sample.outcome)
                    if failureRunContinues {
                        currentFailureRun?.count += 1
                        currentFailureRun?.to = t
                    } else {
                        if let run = currentFailureRun {
                            rawExplanations.append(.failures(outcome: run.outcome, count: run.count, from: run.from, to: run.to))
                        }
                        currentFailureRun = FailureRun(outcome: sample.outcome, count: 1, from: t, to: t)
                    }
                } else {
                    if let run = currentFailureRun {
                        rawExplanations.append(.failures(outcome: run.outcome, count: run.count, from: run.from, to: run.to))
                        currentFailureRun = nil
                    }
                }

                // Rule 3: Cancelled
                if outcomeTreatment == .ignored {
                    if currentCancelledRun != nil {
                        currentCancelledRun?.count += 1
                        currentCancelledRun?.to = t
                    } else {
                        currentCancelledRun = CancelledRun(count: 1, from: t, to: t)
                    }
                } else {
                    if let run = currentCancelledRun {
                        rawExplanations.append(.cancelled(count: run.count, from: run.from, to: run.to))
                        currentCancelledRun = nil
                    }
                }

                // Rule 4: No active session & Rule 5: Window absent (only when canChart)
                if canChart { // rule 4 & 5 check
                    let coreWindows = sample.snapshot?.windows.filter { corePool == nil || $0.pool == corePool } ?? []
                    let coreWithheld = sample.snapshot?.withheld?.filter { corePool == nil || $0.pool == corePool } ?? []
                    // A withheld session was reported, so it is not "No active session".
                    let hasReportedSession = coreWindows.contains { $0.period == .session }
                        || coreWithheld.contains { $0.period == .session }

                    // Rule 4
                    if sessionAbsentMeansInactive {
                        let satisfiesRule4 = (outcomeTreatment == .reading) && !coreWindows.isEmpty && !hasReportedSession
                        if satisfiesRule4 {
                            if isGapFromPrev {
                                if let run = currentNoActiveSessionRun {
                                    rawExplanations.append(.noActiveSession(from: run.from, to: run.to))
                                }
                                currentNoActiveSessionRun = NoActiveSessionRun(from: t, to: t)
                            } else {
                                if currentNoActiveSessionRun != nil {
                                    currentNoActiveSessionRun?.to = t
                                } else {
                                    currentNoActiveSessionRun = NoActiveSessionRun(from: t, to: t)
                                }
                            }
                        } else {
                            if let run = currentNoActiveSessionRun {
                                rawExplanations.append(.noActiveSession(from: run.from, to: run.to))
                                currentNoActiveSessionRun = nil
                            }
                        }
                    }

                    // Rule 5
                    if outcomeTreatment == .reading {
                        let readSatisfiesRule4 = sessionAbsentMeansInactive && !coreWindows.isEmpty && !hasReportedSession

                        for (winID, meta) in observedCoreWindows {
                            let matchingWindow = coreWindows.first { $0.id == winID }
                            if let w = matchingWindow, hasNotEnded(w, at: t) {
                                // Draws a point! Ends any absence run.
                                if let run = currentWindowAbsentRuns[winID] {
                                    rawExplanations.append(.windowAbsent(window: winID, label: meta.latestDisplayLabel, period: meta.latestPeriod, reason: run.reason, from: run.from, to: run.to))
                                    currentWindowAbsentRuns[winID] = nil
                                }
                            } else {
                                let absenceReason: WindowAbsence
                                if matchingWindow != nil {
                                    absenceReason = .pastReset
                                } else if let limit = coreWithheld.first(where: { $0.id == winID }) {
                                    absenceReason = limit.isOutdated(byResetIn: coreWindows, at: t)
                                        ? .pastReset
                                        : .withheld(limit.reason)
                                } else {
                                    absenceReason = .missing
                                }
                                let isExceptedSession = (absenceReason == .missing && meta.latestPeriod == .session && readSatisfiesRule4)

                                if isExceptedSession {
                                    if let run = currentWindowAbsentRuns[winID] {
                                        rawExplanations.append(.windowAbsent(window: winID, label: meta.latestDisplayLabel, period: meta.latestPeriod, reason: run.reason, from: run.from, to: run.to))
                                        currentWindowAbsentRuns[winID] = nil
                                    }
                                } else {
                                    if let run = currentWindowAbsentRuns[winID] {
                                        if isGapFromPrev || run.reason != absenceReason {
                                            rawExplanations.append(.windowAbsent(window: winID, label: meta.latestDisplayLabel, period: meta.latestPeriod, reason: run.reason, from: run.from, to: run.to))
                                            currentWindowAbsentRuns[winID] = WindowAbsentRun(reason: absenceReason, from: t, to: t)
                                        } else {
                                            currentWindowAbsentRuns[winID]?.to = t
                                        }
                                    } else {
                                        currentWindowAbsentRuns[winID] = WindowAbsentRun(reason: absenceReason, from: t, to: t)
                                    }
                                }
                            }
                        }
                    } else {
                        // outcomeTreatment != .reading (failure or cancelled) ends any open windowAbsent runs
                        for (winID, run) in currentWindowAbsentRuns {
                            if let meta = observedCoreWindows[winID] {
                                rawExplanations.append(.windowAbsent(window: winID, label: meta.latestDisplayLabel, period: meta.latestPeriod, reason: run.reason, from: run.from, to: run.to))
                            }
                        }
                        currentWindowAbsentRuns.removeAll()
                    }

                    // Slice 1 line tracking
                    switch outcomeTreatment {
                    case .reading:
                        let drawableWindows = coreWindows.filter { hasNotEnded($0, at: t) }
                        let drawableIDs = Set(drawableWindows.map(\.id))

                        for w in drawableWindows {
                            var tracker = trackers[w.id] ?? WindowTracker()
                            if let lastPoint = tracker.currentRun.last {
                                let gapTooLong = t.timeIntervalSince(lastPoint.t) > 2 * pollInterval
                                // A reading at or past the last point's reset belongs to a new window period; joining
                                // the two would draw a path nobody observed (Mark, 28 Sep). The reset time is not
                                // compared for change: Claude's moves about 1 s on every reading and Antigravity's
                                // 5-hour one moved by up to 47 min with no reset (his history, 28 Sep).
                                let crossedReset = tracker.lastPointResetsAt.map { t >= $0 } ?? false
                                // A dated window that comes back with no reset is drawn as a new period: it was
                                // refilled, its old period ended, or it was a dated idle zero. The break is
                                // deliberately conservative. Joining 54% to 0% would draw a fall nobody used (Codex,
                                // 25 Nov 2026). An untouched window that is then used joins, because nothing ended.
                                let refilled = tracker.lastPointResetsAt != nil && w.resetsAt == nil
                                // A line never crosses a stretch the provider was off, however short (slice 2).
                                let crossedOff = offs.contains { $0.from < t && ($0.until ?? end) > lastPoint.t }
                                if gapTooLong || crossedReset || refilled || crossedOff {
                                    tracker.completedSegments.append(tracker.currentRun)
                                    tracker.currentRun = []
                                }
                            }
                            tracker.currentRun.append(HistoryPoint(t: t, used: w.used, resetsAt: w.resetsAt))
                            tracker.lastPointResetsAt = w.resetsAt
                            tracker.latestPeriod = w.period
                            tracker.latestDisplayLabel = w.displayLabel
                            trackers[w.id] = tracker
                        }

                        for (windowID, var tracker) in trackers {
                            if !drawableIDs.contains(windowID) {
                                if !tracker.currentRun.isEmpty {
                                    tracker.completedSegments.append(tracker.currentRun)
                                    tracker.currentRun = []
                                    trackers[windowID] = tracker
                                }
                            }
                        }

                    case .failure, .ignored:
                        // Close every open run for this provider
                        for (windowID, var tracker) in trackers {
                            if !tracker.currentRun.isEmpty {
                                tracker.completedSegments.append(tracker.currentRun)
                                tracker.currentRun = []
                                trackers[windowID] = tracker
                            }
                        }
                    }
                }

                prevSampleTime = t
            }

            // Close remaining runs
            if let run = currentFailureRun {
                rawExplanations.append(.failures(outcome: run.outcome, count: run.count, from: run.from, to: run.to))
                currentFailureRun = nil
            }
            if let run = currentCancelledRun {
                rawExplanations.append(.cancelled(count: run.count, from: run.from, to: run.to))
                currentCancelledRun = nil
            }
            if let run = currentNoActiveSessionRun {
                rawExplanations.append(.noActiveSession(from: run.from, to: run.to))
                currentNoActiveSessionRun = nil
            }
            for (winID, run) in currentWindowAbsentRuns {
                if let meta = observedCoreWindows[winID] {
                    rawExplanations.append(.windowAbsent(window: winID, label: meta.latestDisplayLabel, period: meta.latestPeriod, reason: run.reason, from: run.from, to: run.to))
                }
            }
            currentWindowAbsentRuns.removeAll()

            // Close every open run for this provider
            for (windowID, var tracker) in trackers {
                if !tracker.currentRun.isEmpty {
                    tracker.completedSegments.append(tracker.currentRun)
                    tracker.currentRun = []
                    trackers[windowID] = tracker
                }
            }

            // Build slice 1 lines
            var lines: [HistoryLine] = []
            for (windowID, tracker) in trackers {
                if !tracker.completedSegments.isEmpty,
                   let period = tracker.latestPeriod,
                   let label = tracker.latestDisplayLabel {
                    lines.append(
                        HistoryLine(
                            window: windowID,
                            period: period,
                            displayLabel: label,
                            segments: tracker.completedSegments
                        )
                    )
                }
            }
            lines.sort { l1, l2 in
                if l1.period != l2.period {
                    return l1.period == .session
                }
                return l1.window.rawValue < l2.window.rawValue
            }

            // Rule 7: Sort explanations
            func explanationRank(_ exp: HistoryExplanation) -> Int {
                switch exp {
                case .off: return 0
                case .noReadings: return 1
                case .failures: return 2
                case .cancelled: return 3
                case .noActiveSession: return 4
                case .windowAbsent: return 5
                }
            }

            func explanationFromDate(_ exp: HistoryExplanation) -> Date {
                switch exp {
                case let .noReadings(from, _): return from
                case let .failures(_, _, from, _): return from
                case let .cancelled(_, from, _): return from
                case let .noActiveSession(from, _): return from
                case let .windowAbsent(_, _, _, _, from, _): return from
                case let .off(from, _): return from
                }
            }

            var sortedExplanations = rawExplanations
            sortedExplanations.sort { lhs, rhs in
                let lhsFrom = explanationFromDate(lhs)
                let rhsFrom = explanationFromDate(rhs)
                if lhsFrom != rhsFrom {
                    return lhsFrom > rhsFrom
                }
                let lhsRank = explanationRank(lhs)
                let rhsRank = explanationRank(rhs)
                if lhsRank != rhsRank {
                    return lhsRank < rhsRank
                }
                if case let .windowAbsent(lhsWin, _, _, _, _, _) = lhs,
                   case let .windowAbsent(rhsWin, _, _, _, _, _) = rhs {
                    return lhsWin.rawValue < rhsWin.rawValue
                }
                return false
            }

            providersHistory.append(
                ProviderHistory(
                    provider: providerID,
                    isRegistered: isRegistered,
                    canChart: canChart,
                    lines: lines,
                    failures: failures,
                    explanations: sortedExplanations,
                    events: events,
                    offStretches: offs
                )
            )
        }

        return UsageHistory(
            span: span,
            start: start,
            end: end,
            providers: providersHistory,
            recordingStartedAt: recordingStartedAt,
            someHistoryUnreadable: someHistoryUnreadable || switchLogUnreadable,
            switchNotRecorded: switchNotRecorded
        )
    }
}
