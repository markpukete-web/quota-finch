import Foundation
@testable import UsageBarDomain
@testable import UsageBarRuntime

// The signatures from before slice 2, for the suites written before off existed. None of their fixtures has an off
// stretch, so the span start never changes their text. Production callers must pass it: a default let a future
// caller drop it and show "Off <range>" where "Off until" belongs (Fable diff review F2, 6 Nov 2026).

extension HistoryWindowPresentation {
    static func explanationText(_ item: HistoryExplanation, provider: ProviderID, name: String, span: HistorySpan,
                                timeZone: TimeZone) -> String {
        explanationText(item, provider: provider, name: name, span: span, timeZone: timeZone, spanStart: .distantPast)
    }

    static func readout(for provider: ProviderHistory, name: String, span: HistorySpan, hover: Date?,
                        timeZone: TimeZone) -> String {
        readout(for: provider, name: name, span: span, hover: hover, timeZone: timeZone, spanStart: .distantPast)
    }
}

extension HistoryPresentation {
    @MainActor
    static func accessibilityLabel(name: String, history: ProviderHistory, span: HistorySpan) -> String {
        accessibilityLabel(name: name, history: history, span: span, spanStart: .distantPast)
    }
}
