import Foundation
import UsageBarDomain
import Combine

/// What History needs to know about providers. The registered list follows the order the user set in Settings, so it
/// changes when they drag a provider (`HistoryLoader.setInputs`).
public struct HistoryInputs: Equatable, Sendable {
    public let registered: [HistoryProviderInput]   // in the stored provider order, as the popover shows it
    public let known: [HistoryProviderInput]        // from KnownProviders
    /// Providers whose last finished switch was off. Not the click: the record lands after it (v1.3 slice 2).
    public let off: Set<ProviderID>
    /// Per provider, the switch number of the last finished step, appended or not. A number past the switch log's
    /// last record proves a lost tail (slice 2 plan, rule 10).
    public let expectedSeq: [ProviderID: Int]

    public init(registered: [HistoryProviderInput], known: [HistoryProviderInput], off: Set<ProviderID> = [],
                expectedSeq: [ProviderID: Int] = [:]) {
        self.registered = registered
        self.known = known
        self.off = off
        self.expectedSeq = expectedSeq
    }
}

/// What the switch log proves, and the two doubts History names apart (F3, Fable's diff review, 6 Nov 2026).
/// `readFailed`: the file was unreadable or a line was skipped. `notRecorded`: the file read cleanly but a click
/// is missing from it. At most one is true.
struct SwitchEvidence {
    let stretches: [ProviderID: [ProviderOffStretch]]
    let readFailed: Bool
    let notRecorded: Bool
}

@MainActor
public final class HistoryLoader: ObservableObject {
    @Published public private(set) var span: HistorySpan
    @Published public private(set) var state: HistoryState = .loading
    public private(set) var isActive = false

    private let reader: (any UsageHistoryReading)?
    private let switchReader: (any ProviderSwitchReading)?
    private let clock: any WallClock
    private var inputs: HistoryInputs

    // Bumped by every event that makes an in-flight load's result obsolete: activating, deactivating, a span
    // change and every newer reload. A result is published only if its generation is still current, so an older
    // load can never overwrite a newer request's state (Codex, plan review F2, 28 Sep 2026).
    private var generation = 0
    private var loadInFlight = false
    private var reloadPending = false
    // The reader callback fires before the builder and publication decision, so tests need this hook to observe the decision.
    var finishHook: (() -> Void)?

    public init(
        reader: (any UsageHistoryReading)?,
        clock: any WallClock,
        inputs: HistoryInputs,
        span: HistorySpan = .day,
        switchReader: (any ProviderSwitchReading)? = nil
    ) {
        self.reader = reader
        self.switchReader = switchReader
        self.clock = clock
        self.inputs = inputs
        self.span = span
    }

    public func activate(span newSpan: HistorySpan? = nil) {
        if let newSpan { span = newSpan }
        isActive = true
        state = .loading   // never show an older load's end time as if it were now
        request()
    }

    public func deactivate() {
        isActive = false
        generation += 1
    }

    public func selectSpan(_ newSpan: HistorySpan) {
        guard newSpan != span else { return }
        span = newSpan
        state = .loading
        request()
    }

    /// A new provider order. An open History reloads at once. A load already running keeps the old order and is
    /// discarded, because `request()` moves the generation on.
    public func setInputs(_ newInputs: HistoryInputs) {
        guard newInputs != inputs else { return }
        inputs = newInputs
        request()
    }

    public func reload() {
        request()   // keep the last result until the newer one arrives, so an open chart does not blink to a spinner after every completed read
    }

    private func request() {
        guard isActive else { return }
        generation += 1
        guard let reader else {
            state = .unreadable   // History not wired: say so, never "No history yet"
            return
        }
        guard !loadInFlight else {
            reloadPending = true
            return
        }
        start(reader)
    }

    private func start(_ reader: any UsageHistoryReading) {
        loadInFlight = true
        let generation = self.generation
        let span = self.span
        let now = clock.now
        let inputs = self.inputs
        let switchReader = self.switchReader
        Task { [weak self] in
            let state = await Task.detached(priority: .userInitiated) {
                let evidence = Self.offStretches(switchReader?.readSwitches(), inputs: inputs, span: span, now: now)
                return UsageHistoryBuilder.state(
                    read: reader.read(span: span, now: now),
                    span: span,
                    now: now,
                    registered: inputs.registered,
                    known: inputs.known,
                    offStretches: evidence.stretches,
                    switchLogUnreadable: evidence.readFailed,
                    switchNotRecorded: evidence.notRecorded
                )
            }.value
            self?.finish(state, generation: generation)
        }
    }

    private func finish(_ state: HistoryState, generation: Int) {
        loadInFlight = false
        if generation == self.generation && isActive {
            self.state = state
        }
        if reloadPending {
            reloadPending = false
            if isActive, let reader { start(reader) }
        }
        finishHook?()
    }

    /// The proven off stretches per provider, and which doubt History must name. No reader: no stretches, no doubt.
    nonisolated static func offStretches(
        _ read: ProviderSwitchRead?,
        inputs: HistoryInputs,
        span: HistorySpan,
        now: Date
    ) -> SwitchEvidence {
        guard let read else { return SwitchEvidence(stretches: [:], readFailed: false, notRecorded: false) }
        let readFailed = read.unreadable || read.skippedLines > 0
        var incomplete = false
        var result: [ProviderID: [ProviderOffStretch]] = [:]
        for provider in Set(inputs.registered.map(\.provider) + inputs.known.map(\.provider)) {
            let proven = ProviderSwitchHistory.offStretches(
                records: read.records, provider: provider, currentlyOff: inputs.off.contains(provider),
                expectedSeq: inputs.expectedSeq[provider], start: now.addingTimeInterval(-span.duration), end: now
            )
            if proven.incomplete { incomplete = true }
            if !proven.stretches.isEmpty { result[provider] = proven.stretches }
        }
        // A bad line leaves a seq hole, so the fold is incomplete too. The bad line explains the hole, so only the
        // read failure is reported. It can also hide a lost click on another provider (F3 plan, "Known limit").
        return SwitchEvidence(stretches: result, readFailed: readFailed, notRecorded: !readFailed && incomplete)
    }

    func setStateForProbe(_ state: HistoryState, span: HistorySpan) {
        self.span = span
        self.state = state
    }
}
