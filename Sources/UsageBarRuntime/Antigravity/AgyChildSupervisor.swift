import Foundation
import UsageBarDomain
import UsageBarProviders

private struct ReadinessAttemptTimeoutError: Error, Sendable {}

/// Serialises multi-step lifecycle transitions (startup reap, spawn-save-publish, termination, shutdown)
/// so that concurrent operations cannot interleave intermediate states.
private actor LifecycleLock {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T: Sendable>(_ body: sending () async throws -> T) async throws -> T {
        if isLocked {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
        isLocked = true
        do {
            let result = try await body()
            unlock()
            return result
        } catch {
            unlock()
            throw error
        }
    }

    func withLockVoid(_ body: sending () async -> Void) async {
        if isLocked {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
        isLocked = true
        await body()
        unlock()
    }

    private func unlock() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            isLocked = false
        }
    }
}

/// Supervises the lifecycle of the spawned `agy` child CLI process.
///
/// Multi-step lifecycle operations (startup reap, spawn/ownership-save/publish, child termination,
/// and application shutdown) are serialised through an async `LifecycleLock`. Individual stored property
/// accesses (`activeChild`, `drainTask`, `idleTimerTask`, `isShuttingDown`,
/// `hasPerformedStartupReap`) are synchronised behind an `NSLock`.
///
/// Destructive signals require exact process identity verification (`pid`, `startTimeMicros`,
/// `executablePath`) immediately prior to both `SIGTERM` and `SIGKILL`, eliminating recycled PID
/// signalling windows.
public final class AgyChildSupervisor: @unchecked Sendable {
    public static let defaultSourceID = try! SourceID(validating: "antigravity.agy.quota-summary")
    public static let defaultSourceDisplayName = "Antigravity CLI (agy)"

    static func generateSecureCsrfNonce() -> SecretString {
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max) }
        let hexString = bytes.map { String(format: "%02x", $0) }.joined()
        return SecretString(hexString)
    }

    private let resolver: AgyBinaryResolver
    private let launcher: any AgyProcessLaunching
    private let ownershipStore: any AgyChildOwnershipStoring
    private let processEnumerator: any ProcessEnumerator
    private let portEnumerator: any ListeningPortEnumerator
    // Internal, not private: ProductionGraphTests checks which loopback client each Antigravity path got.
    let loopbackClient: any AntigravityLoopbackClient
    private let wallClock: any WallClock
    private let sleeper: any Sleeper
    private let readinessTimeout: TimeInterval
    private let shutdownTimeout: TimeInterval
    private let idleTimeout: TimeInterval
    /// Reports a cleanup failure that cannot be thrown.
    ///
    /// `terminateActiveChildLocked` returns `Void` and deliberately keeps the ownership record when
    /// death cannot be established, so a repeated failure to kill a child had no way of reaching
    /// anyone. Nine orphaned `agy` processes ran for 26 hours on 2026-09-02 holding two loopback
    /// ports each, and were found by accident while chasing an unrelated stall. This is the seam
    /// that makes such a leak visible; it does not prevent one.
    private let onCleanupFailure: @Sendable (String) -> Void
    private let onUnrecordedProcess: @Sendable (String) -> Void
    private let onPortDiagnostic: @Sendable (String) -> Void
    private let signalSender: @Sendable (pid_t, Int32) -> Int32
    private let errnoProvider: @Sendable () -> Int32

    private let lifecycleLock = LifecycleLock()
    private let lock = NSLock()
    private var activeChild: AgyLaunchedChild?
    private var drainTask: Task<Void, Never>?
    private var idleTimerTask: Task<Void, Never>?
    private var hasPerformedStartupReap = false
    private var isShuttingDown = false
    /// Set while Antigravity is switched off in Settings. Refuses a spawn exactly as `isShuttingDown` does,
    /// but `resume()` lifts it, where shutdown is permanent (v1.3 Settings, 4 Nov 2026).
    private var isSuspended = false

    public init(
        resolver: AgyBinaryResolver,
        launcher: any AgyProcessLaunching,
        ownershipStore: any AgyChildOwnershipStoring,
        processEnumerator: any ProcessEnumerator,
        portEnumerator: any ListeningPortEnumerator,
        loopbackClient: any AntigravityLoopbackClient,
        wallClock: any WallClock = SystemWallClock(),
        sleeper: any Sleeper = SystemSleeper(),
        readinessTimeout: TimeInterval = 10.0,
        shutdownTimeout: TimeInterval = 2.0,
        idleTimeout: TimeInterval = 900.0,
        signalSender: @escaping @Sendable (pid_t, Int32) -> Int32 = { kill($0, $1) },
        errnoProvider: @escaping @Sendable () -> Int32 = { errno },
        onCleanupFailure: @escaping @Sendable (String) -> Void = { _ in },
        onUnrecordedProcess: @escaping @Sendable (String) -> Void = { _ in },
        onPortDiagnostic: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.resolver = resolver
        self.launcher = launcher
        self.ownershipStore = ownershipStore
        self.processEnumerator = processEnumerator
        self.portEnumerator = portEnumerator
        self.loopbackClient = loopbackClient
        self.wallClock = wallClock
        self.sleeper = sleeper
        self.readinessTimeout = readinessTimeout
        self.shutdownTimeout = shutdownTimeout
        self.idleTimeout = idleTimeout
        self.onCleanupFailure = onCleanupFailure
        self.onUnrecordedProcess = onUnrecordedProcess
        self.onPortDiagnostic = onPortDiagnostic
        self.signalSender = signalSender
        self.errnoProvider = errnoProvider
    }

    private func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func withLifecycleLock<T: Sendable>(_ body: sending () async throws -> T) async throws -> T {
        try await lifecycleLock.withLock(body)
    }

    private func withLifecycleLockVoid(_ body: sending () async -> Void) async {
        await lifecycleLock.withLockVoid(body)
    }

    /// Checks for a pre-existing ownership record at startup and reaps any matching live orphan.
    /// If no ownership record exists, audits running processes for unrecorded `agy` instances.
    /// Reaping requires an exact match on (pid, startTimeMicros, executablePath) before signalling.
    /// The record is only deleted once process death has been established. If process inspection
    /// or binary resolution fails, throws and leaves startup reap retryable on subsequent reads.
    public func performStartupReapIfNeeded() async throws {
        try await withLifecycleLock {
            let alreadyReaped: Bool = withStateLock {
                hasPerformedStartupReap
            }
            guard !alreadyReaped else {
                return
            }

            guard let record = ownershipStore.load() else {
                // Binary resolution failure preserves retryability so subsequent reads
                // can retry once the binary is present or permissions are repaired.
                let resolvedURL = try resolver.resolve()

                let existing: [ProcessHandle]
                do {
                    existing = try processEnumerator.processes(matchingExecutable: resolvedURL.path)
                } catch {
                    // Inspection failure must not be silently swallowed or marked as a completed
                    // audit; throw .transport and leave startup reap retryable.
                    throw ReadFailure.transport("Antigravity process inspection failed: \(error)")
                }

                if !existing.isEmpty {
                    let pids = existing.map { "\($0.pid)" }.joined(separator: ", ")
                    onUnrecordedProcess("Antigravity unrecorded process(es) detected at startup without ownership record: PID(s) \(pids)")
                }
                withStateLock { hasPerformedStartupReap = true }
                return
            }

            let matching: [ProcessHandle]
            do {
                matching = try processEnumerator.processes(matchingExecutable: record.executablePath)
            } catch {
                // Inspection failure is never treated as death and never swallowed silently.
                // Do not mark startup reap complete, allowing a subsequent read to retry.
                throw ReadFailure.transport("Antigravity process inspection failed: \(error)")
            }

            if let live = matching.first(where: {
                $0.pid == record.pid &&
                $0.startTimeMicros == record.startTimeMicros &&
                $0.executablePath == record.executablePath
            }) {
                try await terminateProcess(handle: live)
                ownershipStore.delete()
                withStateLock { hasPerformedStartupReap = true }
            } else {
                // Established that no matching process exists; record is stale or child already exited.
                ownershipStore.delete()
                withStateLock { hasPerformedStartupReap = true }
            }
        }
    }

    public func read(
        intent: Intent = .scheduled,
        startedAt: ContinuousClock.Instant? = nil
    ) async throws -> ProviderReading {
        try Task.checkCancellation()
        let effectiveStart = startedAt ?? ContinuousClock.now
        if withStateLock({ isShuttingDown || isSuspended }) {
            throw CancellationError()
        }

        try await performStartupReapIfNeeded()
        try Task.checkCancellation()

        if withStateLock({ isShuttingDown || isSuspended }) {
            throw CancellationError()
        }

        // 1. Check warm child
        let warmChild = withStateLock { activeChild }
        if let warmChild {
            let isAlive: Bool
            do {
                isAlive = try processEnumerator.isAlive(warmChild.handle)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ReadFailure.transport("Antigravity process inspection failed: \(error)")
            }

            if isAlive {
                resetIdleTimer()
                // The port scan is host-side inspection, like the isAlive checks either side of
                // it, so a scan that fails on a live child costs the child nothing; inside
                // performWarmRead it read as a failed read and was paid for with a respawn of a
                // child no request had reached (Codex, plan review 2026-09-15). A scan can also
                // fail because the child died between the check above and the scan — the Darwin
                // enumerator throws processGone — and that case keeps the classification it always
                // had: cleanup and "warm child process died" (Codex, diff review 2026-09-15).
                let rawPorts: [Int]
                do {
                    rawPorts = try portEnumerator.listeningTCPPorts(for: warmChild.handle)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    let stillAlive = try warmChildStillAlive(warmChild)
                    if !stillAlive {
                        await terminateActiveChild()
                        throw ReadFailure.unavailable(.providerSpawnFailed("Antigravity spawn failed: warm child process died"))
                    }
                    throw ReadFailure.transport("Antigravity process inspection failed: \(error)")
                }
                do {
                    return try await performWarmRead(
                        child: warmChild,
                        rawPorts: rawPorts,
                        intent: intent,
                        startedAt: effectiveStart
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Check liveness FIRST before deciding failure classification (Decision 6):
                    // If process inspection fails, we must NOT treat it as death or swallow it.
                    let stillAlive = try warmChildStillAlive(warmChild)

                    // The child goes either way. A live child that has just failed a read is not
                    // kept for the next one: on 2026-09-15 the child spawned four seconds after
                    // login, before Wi-Fi was up, and answered HTTP 500 "not logged into
                    // Antigravity" to every read after that. This branch reused it because it was
                    // alive, and resetIdleTimer() above ran on each five-minute retry, so the idle
                    // kill never fired either. CodexBar's AntigravityCLISession does the same after
                    // two failures. The error is rethrown as it was: a failed read on a live child
                    // and a child that died are different problems.
                    await terminateActiveChild()
                    if !stillAlive {
                        throw ReadFailure.unavailable(.providerSpawnFailed("Antigravity spawn failed: warm child process died"))
                    }
                    throw error
                }
            } else {
                await terminateActiveChild()
            }
        }

        // 2. Spawn and publish a fresh child under atomic lifecycle transition
        let launchedChild = try await spawnAndPublishChild()

        // 3. Readiness probe (10-second overall deadline)
        do {
            return try await performReadinessProbe(
                child: launchedChild,
                intent: intent,
                startedAt: effectiveStart
            )
        } catch let forced as AntigravityForcedRefreshFailure {
            // The child's cached copy holds an untouched window that a rejected forced answer may contradict. Kept, it
            // would serve that copy to the next scheduled read, which does not force (Codex code review, 25 Nov 2026).
            // So it goes, as a warm child does after a failed read. A new child fetches a fresh copy. Only this read's
            // own child: a read held past a switch Off and On must not end the child started after it.
            await terminateActiveChild(ifStill: launchedChild)
            throw forced
        }
    }

    private func spawnAndPublishChild() async throws -> AgyLaunchedChild {
        try await withLifecycleLock {
            try Task.checkCancellation()
            if withStateLock({ isShuttingDown || isSuspended }) {
                throw CancellationError()
            }

            let canonicalURL = try resolver.resolve()
            try Task.checkCancellation()
            if withStateLock({ isShuttingDown || isSuspended }) {
                throw CancellationError()
            }

            // A record with no in-memory child behind it means an earlier kill did not establish
            // death. The save below would overwrite it, so the previous child is reaped first; if
            // that fails again the spawn is refused and the record kept. The operator sees the pid.
            if let record = ownershipStore.load() {
                do {
                    try await reapRecordedChild(record)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw ReadFailure.unavailable(.providerSpawnFailed(
                        "Antigravity spawn refused: recorded child pid \(record.pid) "
                            + "(start \(record.startTimeMicros)) is not established dead: \(error)"
                    ))
                }
            }

            // The reap above can run for seconds — SIGTERM, a bounded wait, SIGKILL — and neither
            // cancellation nor shutdown() aborts it, so both are checked again here rather than
            // trusted from above the await. Without this a read cancelled mid-reap still launched
            // a child the post-launch guard then had to kill, and if that kill failed the child had
            // no record (Codex, diff review 2026-09-15).
            try Task.checkCancellation()
            if withStateLock({ isShuttingDown || isSuspended }) {
                throw CancellationError()
            }

            let csrfToken = Self.generateSecureCsrfNonce()
            let launchedChild = try launcher.launch(
                request: AgyLaunchRequest(executable: canonicalURL, csrfToken: csrfToken),
                resolver: resolver,
                processEnumerator: processEnumerator
            )

            // Post-launch cancellation / shutdown check: terminate verified child immediately.
            // No ownership record exists yet, so there is nothing to preserve or delete here.
            if Task.isCancelled || withStateLock({ isShuttingDown || isSuspended }) {
                throw await discardLaunchedChild(launchedChild, cause: CancellationError()).error
            }

            // Persist ownership record before publishing active child or serving reads
            let record = AgyChildRecord(
                pid: launchedChild.handle.pid,
                startTimeMicros: launchedChild.handle.startTimeMicros,
                executablePath: canonicalURL.path
            )
            do {
                try ownershipStore.save(record)
            } catch is CancellationError {
                let outcome = await discardLaunchedChild(launchedChild, cause: CancellationError())
                if outcome.establishedDeath {
                    ownershipStore.delete()
                }
                throw outcome.error
            } catch {
                let outcome = await discardLaunchedChild(
                    launchedChild,
                    cause: ReadFailure.unavailable(.providerSpawnFailed(
                        "Antigravity spawn failed: ownership record save failed: \(error)"
                    ))
                )
                if outcome.establishedDeath {
                    ownershipStore.delete()
                }
                throw outcome.error
            }

            // Verify cancellation / shutdown once more before publishing state.
            //
            // Unlike the branches above, the record has already been saved by this point, so the
            // deletion is conditional. Deleting after a failed cleanup would erase the only durable
            // identity for a child that may still be running, leaving nothing for a later startup
            // reap to find.
            if Task.isCancelled || withStateLock({ isShuttingDown || isSuspended }) {
                let outcome = await discardLaunchedChild(launchedChild, cause: CancellationError())
                if outcome.establishedDeath {
                    ownershipStore.delete()
                }
                throw outcome.error
            }

            let onCleanupFailure = self.onCleanupFailure
            if let slaveErr = launchedChild.slaveCloseErrno {
                onCleanupFailure(
                    "Antigravity cleanup failed for pid \(launchedChild.handle.pid) "
                        + "(start \(launchedChild.handle.startTimeMicros), \(launchedChild.handle.executablePath)): "
                        + "close(slaveFD) failed with errno \(slaveErr). "
                        + "The descriptor's state is indeterminate; EOF or hangup may not propagate, "
                        + "so coordinated cancellation from the supervisor may be required."
                )
            }

            let drainTask = Task.detached { [launchedChild, onCleanupFailure] in
                let result = launchedChild.drain()
                if case .abnormal(let err) = result.termination {
                    onCleanupFailure(
                        "Antigravity drain for pid \(launchedChild.handle.pid) terminated abnormally with errno \(err)"
                    )
                }
                if let closeErr = result.closeErrno {
                    onCleanupFailure(
                        "Antigravity cleanup failed for pid \(launchedChild.handle.pid) "
                            + "(start \(launchedChild.handle.startTimeMicros), \(launchedChild.handle.executablePath)): "
                            + "closeMaster failed with errno \(closeErr). "
                            + "The file descriptor may have leaked."
                    )
                }
            }

            // Checked again under the lock that installs the child, so suspension that began after the check
            // above, during the slave-close report for example, cannot publish a child. The discard runs
            // outside the lock. The drain task ends when the discard closes the child's descriptors.
            let published: Bool = withStateLock {
                guard !Task.isCancelled, !isShuttingDown, !isSuspended else { return false }
                self.activeChild = launchedChild
                self.drainTask = drainTask
                return true
            }
            guard published else {
                let outcome = await discardLaunchedChild(launchedChild, cause: CancellationError())
                if outcome.establishedDeath {
                    ownershipStore.delete()
                }
                throw outcome.error
            }

            resetIdleTimer()
            return launchedChild
        }
    }

    private func makeReading(reading: ProviderReading) -> ProviderReading {
        ProviderReading(
            windows: reading.windows,
            pools: reading.pools,
            respondingSource: RespondingSource(
                id: Self.defaultSourceID,
                displayName: Self.defaultSourceDisplayName
            ),
            withheld: reading.withheld
        )
    }

    /// The liveness recheck that classifies a warm failure, shared by the scan catch and the read
    /// catch so the two cannot drift. Throws exactly what the inline check always threw:
    /// cancellation as itself, any other inspection error as `.transport`, so neither is mistaken
    /// for a death.
    private func warmChildStillAlive(_ child: AgyLaunchedChild) throws -> Bool {
        do {
            return try processEnumerator.isAlive(child.handle)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ReadFailure.transport("Antigravity process inspection failed: \(error)")
        }
    }

    private func performWarmRead(
        child: AgyLaunchedChild,
        rawPorts: [Int],
        intent: Intent,
        startedAt: ContinuousClock.Instant
    ) async throws -> ProviderReading {

        let validPorts = AntigravityPortFiltering.filterAndSortValidTCPPorts(rawPorts)
        guard !validPorts.isEmpty else {
            throw ReadFailure.unavailable(.providerNotReady)
        }

        let collector = CandidatePortDiagnosticCollector(phase: "warm")
        defer {
            if let summary = collector.buildSummary() {
                onPortDiagnostic(summary)
            }
        }

        var reducer = CandidateFailureReducer()
        for port in validPorts {
            try Task.checkCancellation()
            let codeHolder = NetworkCodeHolder()
            do {
                let quotaData = try await loopbackClient.retrieveUserQuotaSummary(
                    port: port,
                    csrfToken: child.csrfToken,
                    onNetworkErrorCode: { code in codeHolder.set(code) },
                    onHTTPStatus: { status in codeHolder.setHTTPStatus(status) }
                )
                let rawReading = try AntigravityQuotaDecoder.decode(quotaData)
                let effectiveReading = try await loopbackClient.applyForcedRefreshIfNeeded(
                    cachedReading: rawReading,
                    serverStartedThisRead: false,
                    port: port,
                    csrfToken: child.csrfToken,
                    intent: intent,
                    now: wallClock.now,
                    startedAt: startedAt,
                    onDiagnostic: onPortDiagnostic
                )
                return makeReading(reading: effectiveReading)
            } catch is CancellationError {
                throw CancellationError()
            } catch let forced as AntigravityForcedRefreshFailure {
                // The read ends at a forced failure; trying the next port would send a second forced request. The
                // holder still has the cached request's 200, which does not describe this failure, so it is not passed.
                collector.record(port: port, error: forced.failure, urlCode: codeHolder.get(), httpStatus: nil)
                throw forced
            } catch {
                let urlCode = codeHolder.get()
                let httpStatus = codeHolder.getHTTPStatus()
                collector.record(port: port, error: error, urlCode: urlCode, httpStatus: httpStatus)
                let typedError: ReadFailure
                if let failure = error as? ReadFailure {
                    typedError = failure
                } else if httpStatus != nil {
                    typedError = .transport("Antigravity request failed")
                } else {
                    typedError = .transport("Antigravity quota read failed on warm child: \(error.localizedDescription)")
                }
                reducer.record(failure: typedError, httpStatus: httpStatus)
                continue
            }
        }

        if let selected = reducer.selectedFailure() {
            throw selected
        }
        throw ReadFailure.transport("Antigravity quota read failed on warm child: all ports failed")
    }

    private func performReadinessProbe(
        child: AgyLaunchedChild,
        intent: Intent,
        startedAt: ContinuousClock.Instant
    ) async throws -> ProviderReading {
        let handle = child.handle
        let deadline = wallClock.now.addingTimeInterval(readinessTimeout)
        var lastAttemptTimePerPort: [Int: Date] = [:]
        var reducer = CandidateFailureReducer()
        var attemptWasInFlight = false

        let collector = CandidatePortDiagnosticCollector(phase: "readiness")
        defer {
            if let summary = collector.buildSummary() {
                onPortDiagnostic(summary)
            }
        }

        while wallClock.now < deadline {
            try Task.checkCancellation()

            // Check liveness FIRST (Decision 6)
            let isAlive: Bool
            do {
                isAlive = try processEnumerator.isAlive(handle)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ReadFailure.transport("Antigravity process inspection failed: \(error)")
            }
            guard isAlive else {
                throw ReadFailure.unavailable(.providerSpawnFailed("Antigravity spawn failed: child process died during readiness probe"))
            }

            let rawPorts: [Int]
            do {
                rawPorts = try portEnumerator.listeningTCPPorts(for: handle)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ReadFailure.transport("Antigravity process inspection failed: \(error)")
            }
            let validPorts = AntigravityPortFiltering.filterAndSortValidTCPPorts(rawPorts)

            for port in validPorts {
                let lastTime = lastAttemptTimePerPort[port]
                if lastTime == nil || wallClock.now.timeIntervalSince(lastTime!) >= 1.0 {
                    lastAttemptTimePerPort[port] = wallClock.now
                    let remaining = max(0.01, deadline.timeIntervalSince(wallClock.now))

                    attemptWasInFlight = true
                    let codeHolder = NetworkCodeHolder()
                    do {
                        let data = try await performPerPortAttemptWithTimeout(
                            port: port,
                            csrfToken: child.csrfToken,
                            timeout: remaining,
                            onNetworkErrorCode: { code in codeHolder.set(code) },
                            onHTTPStatus: { status in codeHolder.setHTTPStatus(status) }
                        )
                        attemptWasInFlight = false
                        let rawReading = try AntigravityQuotaDecoder.decode(data)
                        let effectiveReading = try await loopbackClient.applyForcedRefreshIfNeeded(
                            cachedReading: rawReading,
                            serverStartedThisRead: true,
                            port: port,
                            csrfToken: child.csrfToken,
                            intent: intent,
                            now: wallClock.now,
                            startedAt: startedAt,
                            onDiagnostic: onPortDiagnostic
                        )
                        return makeReading(reading: effectiveReading)
                    } catch is ReadinessAttemptTimeoutError {
                        attemptWasInFlight = true
                        collector.record(port: port, error: ReadinessAttemptTimeoutError(), urlCode: codeHolder.get(), httpStatus: nil)
                        break
                    } catch is CancellationError {
                        attemptWasInFlight = false
                        throw CancellationError()
                    } catch let forced as AntigravityForcedRefreshFailure {
                        // A fresh server ends its read only when a forced answer was rejected beside an untouched
                        // cached window (`applyForcedRefreshIfNeeded`). Polling again could fetch the same cached
                        // copy, time out on the second forced request, and publish the 0% the first one contradicted
                        // (Codex, 25 Nov 2026). So the read stops here, as a warm read does, and `read` ends the child.
                        // The holder's 200 belongs to the cached request, so it is not passed.
                        collector.record(port: port, error: forced.failure, urlCode: codeHolder.get(), httpStatus: nil)
                        throw forced
                    } catch {
                        attemptWasInFlight = false
                        let urlCode = codeHolder.get()
                        let httpStatus = codeHolder.getHTTPStatus()
                        collector.record(port: port, error: error, urlCode: urlCode, httpStatus: httpStatus)
                        let typedError: ReadFailure
                        if let failure = error as? ReadFailure {
                            typedError = failure
                        } else if httpStatus != nil {
                            typedError = .transport("Antigravity request failed")
                        } else {
                            typedError = .transport("Antigravity request failed: \(error)")
                        }
                        reducer.record(failure: typedError, httpStatus: httpStatus)
                    }
                }
            }

            try await sleeper.sleep(for: .milliseconds(100))
        }

        // Deadline expired: classification in order (Decision 6)
        let isAlive: Bool
        do {
            isAlive = try processEnumerator.isAlive(handle)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ReadFailure.transport("Antigravity process inspection failed: \(error)")
        }
        guard isAlive else {
            throw ReadFailure.unavailable(.providerSpawnFailed("Antigravity spawn failed: child process died before readiness deadline"))
        }

        if let selected = reducer.selectedFailure() {
            throw selected
        }

        if attemptWasInFlight || !lastAttemptTimePerPort.isEmpty {
            throw ReadFailure.transport("Antigravity discovery timed out")
        }

        throw ReadFailure.unavailable(.providerNotReady)
    }

    private func performPerPortAttemptWithTimeout(
        port: Int,
        csrfToken: SecretString?,
        timeout: TimeInterval,
        onNetworkErrorCode: (@Sendable (Int) -> Void)? = nil,
        onHTTPStatus: (@Sendable (Int) -> Void)? = nil
    ) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await self.loopbackClient.retrieveUserQuotaSummary(
                    port: port,
                    csrfToken: csrfToken,
                    onNetworkErrorCode: onNetworkErrorCode,
                    onHTTPStatus: onHTTPStatus
                )
            }
            group.addTask {
                try await self.sleeper.sleep(for: .seconds(timeout))
                throw ReadinessAttemptTimeoutError()
            }
            guard let result = try await group.next() else {
                throw ReadinessAttemptTimeoutError()
            }
            group.cancelAll()
            return result
        }
    }

    private func resetIdleTimer() {
        withStateLock {
            // A warm read can pass its suspension check and reach here after suspend() cleared the timer.
            guard !isSuspended else { return }
            idleTimerTask?.cancel()
            idleTimerTask = Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.sleeper.sleep(for: .seconds(self.idleTimeout))
                    await self.terminateActiveChild()
                } catch {}
            }
        }
    }

    public func shutdown() async {
        withStateLock { isShuttingDown = true }
        await withLifecycleLockVoid {
            await self.terminateActiveChildLocked()
        }
    }

    /// Antigravity was switched off: refuse every spawn until `resume()` and end the warm child.
    public func suspend() async {
        beginSuspension()
        await terminateActiveChild()
    }

    /// Sets the flag only. Production calls it from `suspend()`, and from `ProductionGraph` at launch, when
    /// Antigravity starts off and there is no warm child to end. A test calls it directly while a spawn holds
    /// the lifecycle lock, where awaiting `terminateActiveChild()` would deadlock.
    func beginSuspension() {
        withStateLock { isSuspended = true }
    }

    /// Antigravity was switched back on. The next read may spawn again.
    public func resume() {
        withStateLock { isSuspended = false }
    }

    public func terminateActiveChild() async {
        await withLifecycleLockVoid {
            await self.terminateActiveChildLocked()
        }
    }

    /// Ends `child` only while it is still the active child. The check and the end run under one lifecycle lock,
    /// and a spawn publishes under the same lock, so no child can be published between them.
    private func terminateActiveChild(ifStill child: AgyLaunchedChild) async {
        await withLifecycleLockVoid {
            guard self.withStateLock({ self.activeChild === child }) else { return }
            await self.terminateActiveChildLocked()
        }
    }

    private func terminateActiveChildLocked() async {
        let (child, drainTask, idleTimerTask): (AgyLaunchedChild?, Task<Void, Never>?, Task<Void, Never>?) = withStateLock {
            let child = activeChild
            let drainTask = self.drainTask
            let idleTimerTask = self.idleTimerTask
            activeChild = nil
            self.drainTask = nil
            self.idleTimerTask = nil
            return (child, drainTask, idleTimerTask)
        }

        idleTimerTask?.cancel()
        drainTask?.cancel()

        if let child {
            do {
                try await terminateProcess(handle: child.handle)
                ownershipStore.delete()
            } catch {
                // The record is deliberately kept: death was not established, so a later startup
                // reap needs this identity to find the child. Report it, because nothing else here
                // can — this path returns Void and has already swallowed the error.
                onCleanupFailure(
                    "Antigravity cleanup failed for pid \(child.handle.pid) "
                        + "(start \(child.handle.startTimeMicros), \(child.handle.executablePath)): \(error). "
                        + "Ownership record kept; the child may still be running."
                )
            }
            if let closeErr = child.closeMaster() {
                onCleanupFailure(
                    "Antigravity cleanup failed for pid \(child.handle.pid) "
                        + "(start \(child.handle.startTimeMicros), \(child.handle.executablePath)): "
                        + "closeMaster failed with errno \(closeErr). "
                        + "The file descriptor may have leaked."
                )
            }
        } else if let record = ownershipStore.load() {
            // No in-memory active process, but pre-existing record found.
            // Establish death before deleting the ownership record.
            do {
                try await reapRecordedChild(record)
            } catch {
                // Same contract as above, for a record with no in-memory child behind it.
                onCleanupFailure(
                    "Antigravity cleanup failed for recorded pid \(record.pid) "
                        + "(start \(record.startTimeMicros), \(record.executablePath)): \(error). "
                        + "Ownership record kept; the child may still be running."
                )
            }
        }
    }

    /// Establishes that the recorded child is dead — killing it first if the record still names a
    /// live process with the same identity — and then deletes the record. Throws, keeping the
    /// record, when death cannot be established.
    ///
    /// Two callers. `terminateActiveChildLocked` reports the throw and carries on, because it
    /// returns Void. `spawnAndPublishChild` refuses to launch on it: the save at the end of a spawn
    /// overwrites the only record of the previous child, and a child whose kill failed and whose
    /// record was then overwritten is an orphan nothing can find (Codex, plan review 2026-09-15;
    /// nine such orphans ran for 26 hours on 2026-09-02).
    private func reapRecordedChild(_ record: AgyChildRecord) async throws {
        let matching = try processEnumerator.processes(matchingExecutable: record.executablePath)
        if let live = matching.first(where: {
            $0.pid == record.pid &&
            $0.startTimeMicros == record.startTimeMicros &&
            $0.executablePath == record.executablePath
        }) {
            try await terminateProcess(handle: live)
        }
        ownershipStore.delete()
    }

    /// Terminates a verified child process using bounded SIGTERM followed by SIGKILL after timeout.
    /// Exact process identity (pid, startTimeMicros, executablePath) is verified immediately before
    /// BOTH SIGTERM and SIGKILL to prevent signalling recycled PIDs.
    public func terminateProcess(handle: ProcessHandle) async throws {
        // Identity check 1 before initial SIGTERM
        let isAlive: Bool
        do {
            isAlive = try processEnumerator.isAlive(handle)
        } catch {
            throw ReadFailure.transport("Antigravity process inspection failed: \(error)")
        }
        guard isAlive else {
            return
        }

        let sigtermResult = signalSender(handle.pid, SIGTERM)
        if sigtermResult != 0 {
            let err = errnoProvider()
            if err == ESRCH {
                return
            }
            throw ReadFailure.transport("Antigravity SIGTERM failed with errno \(err)")
        }

        let deadline = wallClock.now.addingTimeInterval(shutdownTimeout)
        while wallClock.now < deadline {
            try? await sleeper.sleep(for: .milliseconds(100))
            let stillAlive: Bool
            do {
                stillAlive = try processEnumerator.isAlive(handle)
            } catch {
                throw ReadFailure.transport("Antigravity process inspection failed: \(error)")
            }
            if !stillAlive {
                return
            }
        }

        // Identity check 2 immediately before SIGKILL:
        // Confirms child is STILL the owned process before delivering uncatchable kill signal.
        let stillAliveBeforeKill: Bool
        do {
            stillAliveBeforeKill = try processEnumerator.isAlive(handle)
        } catch {
            throw ReadFailure.transport("Antigravity process inspection failed: \(error)")
        }
        guard stillAliveBeforeKill else {
            return
        }

        let sigkillResult = signalSender(handle.pid, SIGKILL)
        if sigkillResult != 0 {
            let err = errnoProvider()
            if err == ESRCH {
                return
            }
            throw ReadFailure.transport("Antigravity SIGKILL failed with errno \(err)")
        }

        // One sample at 50 ms is not a measurement. On 2026-09-18 two dark-wake reads found a
        // SIGKILLed child still in the table at 50 ms and reported it as surviving; both were gone
        // within minutes (pids 4533, 7244). A 184 MB Go binary is not torn down in 50 ms on a
        // machine that is busy waking. Poll to the same deadline SIGTERM gets; the kill cannot be
        // refused, so a child still present after that is the real orphan the check exists for.
        let killDeadline = wallClock.now.addingTimeInterval(shutdownTimeout)
        repeat {
            try? await sleeper.sleep(for: .milliseconds(100))
            let stillAlive: Bool
            do {
                stillAlive = try processEnumerator.isAlive(handle)
            } catch {
                throw ReadFailure.transport("Antigravity process inspection failed: \(error)")
            }
            if !stillAlive {
                return
            }
        } while wallClock.now < killDeadline
        throw ReadFailure.transport("Antigravity child process failed to terminate after SIGKILL")
    }

    func getActiveChild() -> ProcessHandle? {
        withStateLock { activeChild?.handle }
    }

    /// Discards a child that was launched but never published, and returns the error to throw.
    ///
    /// Always closes the PTY master, even when termination fails. The call sites this replaced each
    /// did `try await terminateProcess(...)` followed by `closeMaster()`, so a throwing termination
    /// skipped the close, leaked the descriptor, left a live child with no published ownership,
    /// *and* replaced the caller's real cause — an ownership-save failure, say — with a transport
    /// error, so `agent.log` named the wrong reason.
    ///
    /// When cleanup also fails, both causes survive in one message rather than the last one winning.
    /// Distinct failures staying distinguishable is the defect class this project keeps paying for.
    /// Returns a structured outcome rather than a bare `Error` on purpose. An earlier version
    /// returned only the error, and the one caller that already holds a saved ownership record then
    /// deleted it unconditionally — erasing the sole durable `(pid, startTimeMicros,
    /// executablePath)` identity for a child that cleanup had just failed to kill, so no later
    /// startup reap could ever find it. Collapsing "killed it" and "could not kill it, here is what
    /// to report" into one value is what made that mistake easy to write.
    private func discardLaunchedChild(_ child: AgyLaunchedChild, cause: Error) async -> DiscardOutcome {
        var establishedDeath = false
        var cleanupFailure: String?
        do {
            try await terminateProcess(handle: child.handle)
            establishedDeath = true
        } catch {
            cleanupFailure = "\(error)"
        }
        if let slaveErr = child.slaveCloseErrno {
            let msg = "close(slaveFD) failed with errno \(slaveErr)"
            cleanupFailure = cleanupFailure.map { "\($0); \(msg)" } ?? msg
        }
        if let closeErr = child.closeMaster() {
            let msg = "closeMaster failed with errno \(closeErr)"
            cleanupFailure = cleanupFailure.map { "\($0); \(msg)" } ?? msg
        }

        guard let cleanupFailure else {
            return DiscardOutcome(error: cause, establishedDeath: establishedDeath)
        }

        if case let ReadFailure.unavailable(.providerSpawnFailed(message)) = cause {
            return DiscardOutcome(
                error: ReadFailure.unavailable(.providerSpawnFailed(
                    "\(message); cleanup failed: \(cleanupFailure)"
                )),
                establishedDeath: establishedDeath
            )
        }
        return DiscardOutcome(
            error: ReadFailure.transport("Antigravity cleanup failed after \(cause): \(cleanupFailure)"),
            establishedDeath: establishedDeath
        )
    }

    /// The result of discarding a launched child that was never published.
    ///
    /// `establishedDeath` is the load-bearing half: an ownership record may only be deleted when it
    /// is `true`, because a record is the only way a later startup reap can find a child that is
    /// still running.
    private struct DiscardOutcome {
        let error: Error
        let establishedDeath: Bool
    }

}

enum CandidatePortFailureKind {
    static func label(for error: Error) -> String {
        if let failure = error as? ReadFailure {
            switch failure {
            case .authenticationRequired:
                return "authenticationRequired"
            case .rateLimited:
                return "rateLimited"
            case .transport:
                return "transport"
            case .invalidPayload:
                return "invalidPayload"
            case .unsupportedPayload:
                return "unsupportedPayload"
            case .unavailable(let unavail):
                switch unavail {
                case .providerNotRunning:
                    return "unavailable.providerNotRunning"
                case .credentialMissing:
                    return "unavailable.credentialMissing"
                case .endpointNotFound:
                    return "unavailable.endpointNotFound"
                case .authorizationNeededNotAsked:
                    return "unavailable.authorizationNeededNotAsked"
                case .providerBinaryMissing:
                    return "unavailable.providerBinaryMissing"
                case .providerSpawnFailed(_):
                    return "unavailable." + "providerSpawnFailed"
                case .providerNotReady:
                    return "unavailable.providerNotReady"
                case .authorizationDeclined:
                    return "unavailable.authorizationDeclined"
                case .credentialUnreadable:
                    return "unavailable.credentialUnreadable"
                }
            }
        }
        if error is ReadinessAttemptTimeoutError {
            return "deadline"
        }
        return "unknown"
    }
}

final class NetworkCodeHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var code: Int?
    private var httpStatus: Int?

    func set(_ code: Int) {
        lock.lock()
        self.code = code
        lock.unlock()
    }

    func setHTTPStatus(_ status: Int) {
        guard (100...599).contains(status) else { return }
        lock.lock()
        self.httpStatus = status
        lock.unlock()
    }

    func get() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return self.code
    }

    func getHTTPStatus() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return self.httpStatus
    }
}

struct CandidateFailureReducer {
    private var lastFailure: ReadFailure?
    private var lastHTTPFailure: ReadFailure?

    mutating func record(failure: ReadFailure, httpStatus: Int?) {
        lastFailure = failure
        if let status = httpStatus, (100...599).contains(status) {
            lastHTTPFailure = failure
        }
    }

    func selectedFailure() -> ReadFailure? {
        lastHTTPFailure ?? lastFailure
    }
}

final class CandidatePortDiagnosticCollector: @unchecked Sendable {
    struct AttemptRecord: Sendable {
        let port: Int
        let kind: String
        let urlCode: Int?
        let httpStatus: Int?
    }

    private let lock = NSLock()
    private var attempts: [AttemptRecord] = []
    private var omittedCount: Int = 0
    private let phase: String

    init(phase: String, initialOmittedCount: Int = 0) {
        self.phase = phase
        self.omittedCount = initialOmittedCount
    }

    func record(port: Int, error: Error, urlCode: Int?, httpStatus: Int? = nil) {
        guard !(error is CancellationError) else { return }
        let kind = CandidatePortFailureKind.label(for: error)
        let validatedHTTP = httpStatus.flatMap { (100...599).contains($0) ? $0 : nil }
        lock.lock()
        defer { lock.unlock() }
        if attempts.count < 8 {
            attempts.append(AttemptRecord(port: port, kind: kind, urlCode: urlCode, httpStatus: validatedHTTP))
        } else {
            if omittedCount < Int.max {
                omittedCount += 1
            }
        }
    }

    func buildSummary() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !attempts.isEmpty || omittedCount > 0 else {
            return nil
        }
        var parts: [String] = []
        for record in attempts {
            let urlStr = record.urlCode.map(String.init) ?? "none"
            let httpStr = record.httpStatus.map(String.init) ?? "none"
            parts.append("port=\(record.port),kind=\(record.kind),url=\(urlStr),http=\(httpStr)")
        }
        let attemptsStr = parts.joined(separator: ";")
        return "[AGY-PORT-FAILURES] phase=\(phase) attempts=[\(attemptsStr)] omitted=\(omittedCount)"
    }
}

public final class AgyChildSource: AntigravitySource, Sendable {
    public let sourceID: SourceID
    public let sourceDisplayName: String
    public let supervisor: AgyChildSupervisor

    public init(supervisor: AgyChildSupervisor) {
        self.sourceID = AgyChildSupervisor.defaultSourceID
        self.sourceDisplayName = AgyChildSupervisor.defaultSourceDisplayName
        self.supervisor = supervisor
    }

    public func read(intent: Intent = .scheduled) async throws -> ProviderReading {
        try await supervisor.read(intent: intent, startedAt: ContinuousClock.now)
    }

    public func read(intent: Intent, startedAt: ContinuousClock.Instant) async throws -> ProviderReading {
        try await supervisor.read(intent: intent, startedAt: startedAt)
    }
}
