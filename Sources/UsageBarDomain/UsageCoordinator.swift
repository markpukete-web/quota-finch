import Foundation

/// Deliberately `internal`, not `private`.
///
/// While it was private, the timeout branch of the failure handler could not be reached from a test:
/// it cannot be injected, and driving the real deadline needs `TestSleeper` advanced from another
/// task. Two attempts at that on 2026-09-03 hung and had to be reaped. The consequence was that
/// deleting the `retainsLastGoodOnFailure` guard on the timeout branch left the whole suite green,
/// so nothing stopped a transient timeout from blanking the Claude and Codex rows instead of dimming
/// them. Widening this to internal is the cheapest way to make that branch testable.
struct TimeoutError: Error, Sendable {}

public actor UsageCoordinator {
    private let registry: ProviderRegistry
    private let stateStore: any ProviderStateStore
    private let snapshotStore: any ProviderSnapshotStore
    private let sampleLog: any UsageSampleLog
    private let wallClock: any WallClock
    private let sleeper: any Sleeper
    private let diagnostics: any CoordinatorDiagnostics
    private let timeout: Duration
    private let automaticReadsAllowed: (@Sendable () -> Bool)?
    private var _states: [ProviderID: ProviderState] = [:]
    private var nextFlightId: UInt64 = 1
    /// Providers Mark switched off in Settings. Polarity: **off**. `refreshOne` refuses every read of one.
    private var offProviders: Set<ProviderID>
    /// The task running each provider's current read, so off can cancel it without waiting.
    private var inFlightReads: [ProviderID: InFlightRead] = [:]
    private var observers: [UUID: AsyncStream<[ProviderID: ProviderState]>.Continuation] = [:]

    public init(
        registry: ProviderRegistry,
        stateStore: any ProviderStateStore,
        snapshotStore: any ProviderSnapshotStore,
        sampleLog: any UsageSampleLog = InMemoryUsageSampleLog(),
        wallClock: any WallClock,
        sleeper: any Sleeper,
        diagnostics: any CoordinatorDiagnostics,
        timeout: Duration = .seconds(20),
        automaticReadsAllowed: (@Sendable () -> Bool)? = nil,
        initiallyOff: Set<ProviderID> = [],
        snapshotsValidFrom: [ProviderID: Date] = [:]
    ) throws {
        guard timeout > .zero else {
            throw CoordinatorConfigurationError.invalidTimeout(timeout)
        }
        self.registry = registry
        self.stateStore = stateStore
        self.snapshotStore = snapshotStore
        self.sampleLog = sampleLog
        self.wallClock = wallClock
        self.sleeper = sleeper
        self.diagnostics = diagnostics
        self.timeout = timeout
        self.automaticReadsAllowed = automaticReadsAllowed
        self.offProviders = initiallyOff

        let now = wallClock.now
        for provider in registry.descriptors.keys {
            let restoredPolling = stateStore.load(provider)?.sanitizedForLoad(now: now)
            let lastGood: ProviderSnapshot? = {
                guard let descriptor = registry.descriptors[provider],
                      descriptor.retainsLastGoodOnFailure else {
                    return nil
                }
                let snapshot = snapshotStore.load(provider)
                // A cached snapshot outlives launches and the registered descriptor can change between
                // them, so admit it only when its source matches the descriptor's source.
                // A responding-source provider enabling restoration needs an explicitly designed
                // accepted source set.
                guard snapshot?.source == descriptor.source else { return nil }
                return snapshot
            }()
            var state = restoredPolling.map { ProviderState(from: $0, lastGood: lastGood) }
                ?? ProviderState(lastGood: lastGood, status: .idle)
            // An off provider shows no numbers, and a reading from before its last off stretch is not current.
            // "At or before" the cutoff, because a coarse clock can give an old completion the commit's time.
            // Setting nil keeps `lastSuccess`, so Settings still shows when the last good read was.
            let predatesOn = snapshotsValidFrom[provider].map { cutoff in
                state.lastGood.map { $0.readAt <= cutoff } ?? false
            } ?? false
            if initiallyOff.contains(provider) || predatesOn {
                state.lastGood = nil
            }
            _states[provider] = state
        }
    }

    public func states() -> [ProviderID: ProviderState] {
        _states
    }

    /// Recovery scheduling failed independently of a provider read. Never log the arbitrary error.
    public func recordRecoveryTimerFailure(_ provider: ProviderID) {
        diagnostics.record(.failure(provider, reason: .unknown, detail: "Connectivity recovery timer failed"))
    }

    public func observe() -> AsyncStream<[ProviderID: ProviderState]> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: [ProviderID: ProviderState].self,
            bufferingPolicy: .bufferingNewest(1)
        )
        let id = UUID()
        observers[id] = continuation
        continuation.onTermination = { [weak self, id] _ in
            Task { [weak self] in
                await self?.removeObserver(id: id)
            }
        }
        continuation.yield(_states)
        return stream
    }

    private func removeObserver(id: UUID) {
        observers.removeValue(forKey: id)
    }

    private func notifyObservers() {
        let current = _states
        for (id, continuation) in observers {
            let result = continuation.yield(current)
            if case .terminated = result {
                observers.removeValue(forKey: id)
            }
        }
    }

    public enum ProviderRefreshResult: Equatable, Sendable {
        case cancelled
        case unregistered
        case denied(DenialReason, state: ProviderState)
        case superseded
        case completed(ProviderState)
    }

    public func refresh(_ provider: ProviderID? = nil, intent: Intent = .scheduled) async {
        if let provider {
            _ = await refreshOne(provider, intent: intent)
        } else {
            await withTaskGroup(of: Void.self) { group in
                for id in self.registry.descriptors.keys {
                    group.addTask {
                        _ = await self.refreshOne(id, intent: intent)
                    }
                }
            }
        }
    }

    @discardableResult
    public func refreshOne(_ provider: ProviderID, intent: Intent = .scheduled) async -> ProviderRefreshResult {
        guard !Task.isCancelled else { return .cancelled }

        guard let descriptor = registry.descriptors[provider],
              let reader = registry.readers[provider],
              var state = _states[provider] else {
            return .unregistered
        }

        // Before the automatic-read gate, so a provider Mark switched off writes no [AUTO_READ] line.
        if offProviders.contains(provider) {
            return .denied(.providerOff, state: state)
        }

        if intent != .userInitiated, let gate = automaticReadsAllowed, !gate() {
            diagnostics.record(.automaticReadAdmission(provider, intent: intent, allowed: false))
            return .denied(.automaticReadsPaused, state: state)
        }

        let now = wallClock.now
        let decision = AdmissionPolicy.evaluate(state: state, descriptor: descriptor, intent: intent, now: now)

        switch decision {
        case .deny(let reason):
            return .denied(reason, state: state)
        case .allow(let clearingGenericBackoff, let resettingFailureCount):
            if clearingGenericBackoff {
                state.nextAttemptAt = nil
            }
            if resettingFailureCount {
                state.consecutiveFailures = 0
            }
        }

        if automaticReadsAllowed != nil, intent != .userInitiated {
            diagnostics.record(.automaticReadAdmission(provider, intent: intent, allowed: true))
        }

        let flight = FlightToken(id: nextFlightId)
        nextFlightId &+= 1

        let previousStatus = state.status
        state.flight = flight
        state.lastAttempt = now
        if case .authenticationRequired = previousStatus, intent == .userInitiated {
            state.hasConsumedAuthRecovery = true
        }
        state.status = .refreshing
        _states[provider] = state
        notifyObservers()

        persistState(provider: provider, state: state)

        // The read runs in its own task so `setProviderOff` can cancel it directly. The group child cancels
        // its own captured handle, never a lookup in `inFlightReads`, so the timeout and a cancelled parent
        // still cancel the read as before.
        let readTask = Task { try await Self.runRead(reader, intent: intent) }
        inFlightReads[provider] = InFlightRead(flight: flight, task: readTask)

        let readResult: Result<ProviderReading, Error> = await withTaskGroup(of: Result<ProviderReading, Error>.self) { group in
            group.addTask {
                do {
                    let reading = try await withTaskCancellationHandler {
                        try await readTask.value
                    } onCancel: {
                        readTask.cancel()
                    }
                    return .success(reading)
                } catch {
                    return .failure(error)
                }
            }

            group.addTask {
                do {
                    try await self.sleeper.sleep(for: self.timeout)
                    return .failure(TimeoutError())
                } catch {
                    return .failure(error)
                }
            }

            let first = await group.next()!
            group.cancelAll()
            return first
        }

        let parentCancelled = Task.isCancelled

        // Before the flight check, so a superseded read removes its entry too. Only its own: after off and on,
        // the entry may already belong to a newer flight that off must still be able to cancel.
        defer {
            if inFlightReads[provider]?.flight == flight {
                inFlightReads[provider] = nil
            }
        }

        guard var currentState = _states[provider], currentState.flight == flight else {
            return .superseded
        }
        currentState.flight = nil
        let completionNow = wallClock.now
        currentState.lastCompleted = completionNow

        let wasConsumedAuthRecovery = currentState.hasConsumedAuthRecovery
        currentState.hasConsumedAuthRecovery = false

        if parentCancelled {
            currentState.status = .idle
            _states[provider] = currentState
            diagnostics.record(.failure(provider, reason: .cancelled))
            persistState(provider: provider, state: currentState)
            notifyObservers()
            return .cancelled
        }

        switch readResult {
        case .success(let reading):
            let source = reading.respondingSource?.id ?? descriptor.source
            let sourceDisplayName = reading.respondingSource?.displayName ?? descriptor.sourceDisplayName
            let snapshot = ProviderSnapshot(
                provider: provider,
                reading: reading,
                source: source,
                sourceDisplayName: sourceDisplayName,
                readAt: completionNow
            )
            currentState.lastGood = snapshot
            currentState.status = .live
            currentState.consecutiveFailures = 0
            currentState.nextAttemptAt = nil
            currentState.notBefore = nil
            _states[provider] = currentState

            persistSnapshot(provider: provider, snapshot: snapshot)
            persistState(provider: provider, state: currentState)

        case .failure(let error):
            if let record = ProviderFailureRecord.make(error: error, at: completionNow) {
                currentState.lastFailure = record
            }
            if error is TimeoutError {
                if !descriptor.retainsLastGoodOnFailure {
                    currentState.lastGood = nil
                }
                currentState.status = .failed("Request timed out")
                _states[provider] = currentState
                diagnostics.record(.failure(provider, reason: .timedOut))
                persistState(provider: provider, state: currentState)
            } else if error is CancellationError {
                currentState.status = .idle
                _states[provider] = currentState
                diagnostics.record(.failure(provider, reason: .cancelled))
                persistState(provider: provider, state: currentState)
            } else if let failure = error as? ReadFailure {
                if !descriptor.retainsLastGoodOnFailure {
                    currentState.lastGood = nil
                }
                switch failure {
                case .unavailable(let unavail):
                    currentState.status = .unavailable(unavail)
                    let detail: String? = ProviderFailureRecord.unavailabilityDetailText(unavail)
                    diagnostics.record(.failure(provider, reason: .providerUnavailable, detail: detail))
                case .authenticationRequired(let remedy):
                    currentState.status = .authenticationRequired(remedy: remedy)
                    currentState.hasConsumedAuthRecovery = wasConsumedAuthRecovery
                    diagnostics.record(.failure(provider, reason: .authFailure, detail: remedy))
                case .rateLimited(let until):
                    currentState.status = .rateLimited(until: until)
                    currentState.notBefore = until
                    diagnostics.record(.rateLimited(provider, until: until))
                case .transport(let msg):
                    currentState.status = .failed(msg)
                    diagnostics.record(.failure(provider, reason: .transport, detail: msg))
                case .invalidPayload(let msg), .unsupportedPayload(let msg):
                    currentState.status = .failed(msg)
                    diagnostics.record(.failure(provider, reason: .payload, detail: msg))
                }

                let effect = FailurePolicy.effect(for: failure)
                switch effect {
                case .exponentialBackoff:
                    // A wake read is an extra attempt beside the scheduled ramp; counting it, or moving the
                    // deadline, doubled the wait or starved the scheduled read; Ruling 2's purpose kept,
                    // mechanism amended 3 Oct 2026 (wake retry plan).
                    if intent != .wake {
                        currentState.consecutiveFailures += 1
                        let isStartupTransport: Bool = {
                            guard currentState.lastGood == nil else { return false }
                            if case .transport = failure { return true }
                            return false
                        }()

                        if isStartupTransport, let shortDelay = FailurePolicy.startupTransportRetryDelay(consecutiveFailures: currentState.consecutiveFailures) {
                            currentState.nextAttemptAt = completionNow.addingTimeInterval(shortDelay)
                        } else if isStartupTransport {
                            currentState.nextAttemptAt = completionNow.addingTimeInterval(descriptor.pollInterval)
                        } else {
                            currentState.nextAttemptAt = FailurePolicy.nextBackoffDeadline(
                                baseInterval: descriptor.pollInterval,
                                consecutiveFailures: currentState.consecutiveFailures,
                                now: completionNow
                            )
                        }
                    }
                case .providerDeadline(let until):
                    currentState.notBefore = until
                case .normalCadence:
                    currentState.nextAttemptAt = nil
                case .cancelled, .timedOut:
                    break
                }

                _states[provider] = currentState
                persistState(provider: provider, state: currentState)
            } else {
                if !descriptor.retainsLastGoodOnFailure {
                    currentState.lastGood = nil
                }
                let unknownMsg = ProviderFailureRecord.unknownErrorDetailText(error)
                currentState.status = .failed("Unknown error")
                if intent != .wake {
                    currentState.consecutiveFailures += 1
                    currentState.nextAttemptAt = FailurePolicy.nextBackoffDeadline(
                        baseInterval: descriptor.pollInterval,
                        consecutiveFailures: currentState.consecutiveFailures,
                        now: completionNow
                    )
                }
                _states[provider] = currentState
                diagnostics.record(.failure(provider, reason: .unknown, detail: unknownMsg))
                persistState(provider: provider, state: currentState)
            }
        }

        // Usage sample recording: appends one record per completed read (live or failure).
        // On failure, snapshot remains nil even when retainsLastGoodOnFailure retains an older reading,
        // preventing stale data from being recorded as new. A failed write records .sampleWriteFailed
        // without affecting coordinator state.
        let sampleOutcome: String
        let sampleSnapshot: ProviderSnapshot?
        switch readResult {
        case .success:
            sampleOutcome = UsageSample.liveOutcome
            sampleSnapshot = currentState.lastGood
        case .failure(let error):
            sampleOutcome = UsageSample.outcome(for: error)
            sampleSnapshot = nil
        }
        let sample = UsageSample(
            v: 1,
            t: completionNow,
            provider: provider,
            outcome: sampleOutcome,
            snapshot: sampleSnapshot
        )
        do {
            try sampleLog.append(sample)
        } catch {
            diagnostics.record(.failure(provider, reason: .sampleWriteFailed))
        }

        notifyObservers()
        return .completed(currentState)
    }

    private struct InFlightRead {
        let flight: FlightToken
        let task: Task<ProviderReading, Error>
    }

    /// The body of every read task. A task cancelled before it starts still runs its body, so the entry
    /// check is what stops off, arriving first, from letting the read reach the reader at all.
    static func runRead(_ reader: any UsageReader, intent: Intent) async throws -> ProviderReading {
        try Task.checkCancellation()
        return try await reader.read(intent: intent)
    }

    /// Polarity: **off**. `true` switches the provider off, `false` back on. Returns `wallClock.now` read at
    /// the commit. The status item stores an On commit's time as the provider's on-since cutoff: every read
    /// that completed before it completed on this actor, so its `readAt` is at or before the returned time.
    ///
    /// Off withdraws the numbers in memory and leaves the snapshot on disk. It cancels a read in flight
    /// before returning, because `Task.cancel()` sets the flag at once, and clears the flight, so the flight
    /// check in `refreshOne` returns `.superseded` and the cancelled read writes no state, snapshot, sample or
    /// diagnostic (Codex F3 on the v1.3 plan, 4 Nov 2026). Deadlines stay: on is not a Refresh.
    ///
    /// On only lifts the refusal. It starts no read and restores no numbers. The caller starts the read.
    @discardableResult
    public func setProviderOff(_ provider: ProviderID, _ isOff: Bool) -> Date {
        let now = wallClock.now
        guard var state = _states[provider] else { return now }
        if isOff {
            offProviders.insert(provider)
            state.lastGood = nil
            if state.flight != nil {
                inFlightReads.removeValue(forKey: provider)?.task.cancel()
                state.flight = nil
                state.status = .idle
                // A recovery consumed by the read off just discarded never got its answer, so it is refunded.
                // Only then: a recovery that completed still stands, or off and on would reopen the minimum
                // interval for the same sign-in failure (Codex F1 on Tasks 1-3, 6 Nov 2026).
                state.hasConsumedAuthRecovery = false
            }
        } else {
            offProviders.remove(provider)
        }
        _states[provider] = state
        persistState(provider: provider, state: state)
        notifyObservers()
        return now
    }

    private func persistState(provider: ProviderID, state: ProviderState) {
        do {
            try stateStore.save(state.pollingState(for: provider))
        } catch {
            diagnostics.record(.failure(provider, reason: .stateSaveFailed))
        }
    }

    private func persistSnapshot(provider: ProviderID, snapshot: ProviderSnapshot) {
        do {
            try snapshotStore.save(snapshot)
        } catch {
            diagnostics.record(.failure(provider, reason: .snapshotSaveFailed))
        }
    }
}
