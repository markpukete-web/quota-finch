import Combine
import Foundation
import UsageBarDomain

public enum TokensState: Equatable, Sendable {
    case unwired                       // no ledger: say so, never "no tokens"
    case loading
    case loaded([ProviderID: TokenLogRead], calendar: Calendar)
}

/// Loads the Tokens view the way `HistoryLoader` loads History: one read in flight, a pending reload, and a result
/// published only while the view is active and the read is still the newest one asked for.
@MainActor
public final class TokensLoader: ObservableObject {
    @Published public private(set) var state: TokensState
    public private(set) var isActive = false

    private let ledger: TokenLedger?
    private let calendar: @Sendable () -> Calendar
    // Bumped by activating, deactivating and every newer reload. An older read's result is dropped, as in
    // `HistoryLoader` (Codex, plan review F2, 28 Sep 2026).
    private var generation = 0
    private var loadInFlight = false
    private var reloadPending = false
    // Runs after each finished read and the publication decision, so tests can observe that decision.
    var finishHook: (() -> Void)?

    public init(ledger: TokenLedger?, calendar: @escaping @Sendable () -> Calendar = { .current }) {
        self.ledger = ledger
        self.calendar = calendar
        self.state = ledger == nil ? .unwired : .loading
    }

    public func activate() {
        isActive = true
        if ledger != nil { state = .loading }   // never show an older read as if it were now
        request()
    }

    public func deactivate() {
        isActive = false
        generation += 1
    }

    /// Keeps the last result on screen until the newer one arrives.
    public func reload() {
        request()
    }

    private func request() {
        guard isActive else { return }
        generation += 1
        guard let ledger else {
            state = .unwired
            return
        }
        guard !loadInFlight else {
            reloadPending = true
            return
        }
        start(ledger)
    }

    private func start(_ ledger: TokenLedger) {
        loadInFlight = true
        let generation = self.generation
        let calendar = self.calendar()
        Task { [weak self] in
            let reads = await ledger.read(calendar: calendar)
            self?.finish(reads, calendar: calendar, generation: generation)
        }
    }

    private func finish(_ reads: [ProviderID: TokenLogRead], calendar: Calendar, generation: Int) {
        loadInFlight = false
        if generation == self.generation && isActive {
            state = .loaded(reads, calendar: calendar)
        }
        if reloadPending {
            reloadPending = false
            if isActive, let ledger { start(ledger) }
        }
        finishHook?()
    }

    func setStateForProbe(_ state: TokensState) {
        self.state = state
    }
}
