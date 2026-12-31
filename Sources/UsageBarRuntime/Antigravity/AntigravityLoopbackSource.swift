import Foundation
import os
import UsageBarDomain
import UsageBarProviders

private struct AntigravityLoopbackTimeoutError: Error, Sendable {}

public final class AntigravityLoopbackSource: AntigravitySource, Sendable {
    public static let defaultExecutablePath = "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
    public static let defaultHubExecutablePath: String = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent(".gemini/bin/agy").path
    public static let defaultExecutablePaths: [String] = [defaultExecutablePath, defaultHubExecutablePath]

    private struct ServerKey: Hashable, Sendable {
        let pid: Int32
        let startTimeMicros: Int64
        let port: Int
    }

    private struct ContradictionEntry: Sendable {
        var observation: UInt64
        var failure: ReadFailure?
    }

    private struct ContradictionState: Sendable {
        var lastObservation: UInt64 = 0
        var entries: [ServerKey: ContradictionEntry] = [:]
    }

    public let sourceID: SourceID
    public let sourceDisplayName: String
    private let processEnumerator: any ProcessEnumerator
    private let portEnumerator: any ListeningPortEnumerator
    // Internal, not private: ProductionGraphTests checks which loopback client each Antigravity path got.
    let loopbackClient: any AntigravityLoopbackClient
    private let discoveryFileReader: AntigravityDiscoveryFileReader
    private let sleeper: any Sleeper
    private let executablePaths: [String]
    private let hubExecutablePath: String
    private let wallClock: any WallClock
    private let onDiagnostic: @Sendable (String) -> Void
    /// The rejection of a forced answer that arrived while the server's cached copy held an untouched window,
    /// keyed per `(pid, startTimeMicros, port)` so one server's clean answer cannot clear another server's
    /// contradiction and a restarted generation never inherits an old rejection.
    ///
    /// Ordered by observation number (Codex code review F1): each read takes a monotonic number immediately
    /// before `retrieveUserQuotaSummary`, so a read that started earlier can never undo a later read's write
    /// regardless of completion order.
    ///
    /// No pruning by process list: a cancelled read can resume with an old list (Codex N3). No size cap:
    /// age is no evidence a process has exited, and Darwin `pbi_start_tvsec` is wall-clock so a backwards
    /// clock step could make a newer generation look older.
    /// ponytail: bounded in practice to one small entry for each server generation and port that has
    /// answered, kept until Quota Finch quits.
    private let contradiction = OSAllocatedUnfairLock(initialState: ContradictionState())

    public init(
        processEnumerator: any ProcessEnumerator,
        portEnumerator: any ListeningPortEnumerator,
        loopbackClient: any AntigravityLoopbackClient,
        discoveryFileReader: AntigravityDiscoveryFileReader,
        sleeper: any Sleeper = SystemSleeper(),
        executablePaths: [String] = AntigravityLoopbackSource.defaultExecutablePaths,
        hubExecutablePath: String = AntigravityLoopbackSource.defaultHubExecutablePath,
        wallClock: any WallClock = SystemWallClock(),
        onDiagnostic: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.sourceID = try! SourceID(validating: "antigravity.local.quota-summary")
        self.sourceDisplayName = "Antigravity Language Server"
        self.processEnumerator = processEnumerator
        self.portEnumerator = portEnumerator
        self.loopbackClient = loopbackClient
        self.discoveryFileReader = discoveryFileReader
        self.sleeper = sleeper
        self.executablePaths = executablePaths
        self.hubExecutablePath = hubExecutablePath
        self.wallClock = wallClock
        self.onDiagnostic = onDiagnostic
    }

    public func read(intent: Intent = .scheduled) async throws -> ProviderReading {
        try await read(intent: intent, startedAt: ContinuousClock.now)
    }

    public func read(intent: Intent, startedAt: ContinuousClock.Instant) async throws -> ProviderReading {
        try Task.checkCancellation()

        return try await withThrowingTaskGroup(of: ProviderReading.self) { group in
            // Discovery and extraction task
            group.addTask {
                try await self.performDiscoveryAndRead(intent: intent, startedAt: startedAt)
            }

            // 15-second total discovery timeout timer
            group.addTask {
                try await self.sleeper.sleep(for: .seconds(15))
                throw AntigravityLoopbackTimeoutError()
            }

            do {
                guard let firstResult = try await group.next() else {
                    throw ReadFailure.transport("Antigravity discovery terminated unexpectedly")
                }
                group.cancelAll()
                return firstResult
            } catch is AntigravityLoopbackTimeoutError {
                group.cancelAll()
                throw ReadFailure.transport("Antigravity discovery timed out")
            } catch is CancellationError {
                group.cancelAll()
                throw CancellationError()
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    private func performDiscoveryAndRead(
        intent: Intent,
        startedAt: ContinuousClock.Instant
    ) async throws -> ProviderReading {
        var matchingHandles: [ProcessHandle] = []
        do {
            for path in executablePaths {
                matchingHandles.append(contentsOf: try processEnumerator.processes(matchingExecutable: path))
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ReadFailure.transport("Antigravity process inspection failed")
        }

        guard !matchingHandles.isEmpty else {
            throw ReadFailure.unavailable(.providerNotRunning)
        }

        if matchingHandles.count > 8 {
            throw ReadFailure.transport("Antigravity process inspection failed")
        }

        // Numerical PID sort
        let sortedHandles = matchingHandles.sorted(by: { $0.pid < $1.pid })
        var firstDiscoveryError: ReadFailure?

        for handle in sortedHandles {
            try Task.checkCancellation()

            // The hub path never calls `secretFlag` (Codex N5): if the resolver aliases Quota Finch's own
            // child to the hub path, skipping `secretFlag` keeps the owned child on the supervisor path
            // instead. The enumerator may still read the exec-time path from `KERN_PROCARGS2`.
            if handle.executablePath == hubExecutablePath {
                if let reading = try await readViaDiscoveryFile(
                    handle: handle,
                    intent: intent,
                    startedAt: startedAt,
                    firstDiscoveryError: &firstDiscoveryError
                ) {
                    return reading
                }
                continue
            }

            let csrfToken: SecretString?
            do {
                csrfToken = try processEnumerator.secretFlag(.csrfToken, for: handle)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ReadFailure.transport("Antigravity process inspection failed")
            }

            guard let csrfToken = csrfToken else {
                if let reading = try await readViaDiscoveryFile(
                    handle: handle,
                    intent: intent,
                    startedAt: startedAt,
                    firstDiscoveryError: &firstDiscoveryError
                ) {
                    return reading
                }
                continue
            }

            let rawPorts: [Int]
            do {
                rawPorts = try portEnumerator.listeningTCPPorts(for: handle)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ReadFailure.transport("Antigravity process inspection failed")
            }

            let uniqueSortedPorts = AntigravityPortFiltering.filterAndSortValidTCPPorts(rawPorts)

            if uniqueSortedPorts.count > 16 {
                throw ReadFailure.transport("Antigravity process inspection failed")
            }

            for port in uniqueSortedPorts {
                try Task.checkCancellation()

                let probeOk: Bool
                do {
                    probeOk = try await loopbackClient.probeGetUnleashData(port: port, csrfToken: csrfToken)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Treat probe connection/TLS/timeout failure as missed candidate
                    continue
                }

                try Task.checkCancellation()

                guard probeOk else {
                    continue
                }

                // Re-verify exact handle with isAlive immediately before quota read
                let isAlive: Bool
                do {
                    isAlive = try processEnumerator.isAlive(handle)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw ReadFailure.transport("Antigravity process inspection failed")
                }

                guard isAlive else {
                    continue
                }

                let observation = nextObservation()
                let quotaData: Data
                do {
                    quotaData = try await loopbackClient.retrieveUserQuotaSummary(port: port, csrfToken: csrfToken)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let failure as ReadFailure {
                    throw failure
                } catch {
                    throw ReadFailure.transport("Antigravity quota request failed")
                }

                try Task.checkCancellation()

                return try await finishQuotaRead(
                    quotaData: quotaData,
                    serverKey: ServerKey(pid: handle.pid, startTimeMicros: handle.startTimeMicros, port: port),
                    observation: observation,
                    csrfToken: csrfToken,
                    intent: intent,
                    startedAt: startedAt,
                    revalidate: nil
                )
            }
        }

        if let firstDiscoveryError {
            throw firstDiscoveryError
        }

        throw ReadFailure.unavailable(.endpointNotFound)
    }

    private func readViaDiscoveryFile(
        handle: ProcessHandle,
        intent: Intent,
        startedAt: ContinuousClock.Instant,
        firstDiscoveryError: inout ReadFailure?
    ) async throws -> ProviderReading? {
        let lookup: AntigravityDiscoveryLookup
        do {
            lookup = try discoveryFileReader.lookup(pid: handle.pid, startedAt: handle.startTime)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AntigravityDiscoveryFileError {
            let msg = Self.discoveryErrorMessage(error)
            onDiagnostic(msg)
            if firstDiscoveryError == nil {
                firstDiscoveryError = .transport(msg)
            }
            return nil
        }

        let record: AntigravityDiscoveryRecord
        switch lookup {
        case .found(let found):
            record = found
        case .absent(let absence):
            onDiagnostic("Antigravity server has no discovery record: \(absence.rawValue)")
            return nil
        }

        let rawPorts: [Int]
        do {
            rawPorts = try portEnumerator.listeningTCPPorts(for: handle)
        } catch is CancellationError {
            throw CancellationError()
        } catch ProcessInspectionError.processGone {
            onDiagnostic("Antigravity server exited before quota read")
            return nil
        } catch {
            throw ReadFailure.transport("Antigravity process inspection failed")
        }

        guard rawPorts.contains(record.httpsPort) else {
            onDiagnostic("Antigravity discovery record port not listening")
            return nil
        }

        let isAlive: Bool
        do {
            isAlive = try processEnumerator.isAlive(handle)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ReadFailure.transport("Antigravity process inspection failed")
        }

        guard isAlive else {
            onDiagnostic("Antigravity server exited before quota read")
            return nil
        }

        try Task.checkCancellation()

        // No GetUnleashData probe on the file path: measured 3 Dec 2026 on Antigravity.app 2.37.0 and
        // IDE 2.9.0, GetUnleashData returns 404 on both RPC ports, and the file already names httpsPort.
        let observation = nextObservation()
        let quotaData: Data
        do {
            quotaData = try await loopbackClient.retrieveUserQuotaSummary(port: record.httpsPort, csrfToken: record.csrfToken)
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as ReadFailure {
            throw failure
        } catch {
            throw ReadFailure.transport("Antigravity quota request failed")
        }

        try Task.checkCancellation()

        let port = record.httpsPort
        let revalidate: @Sendable () throws -> Bool = { [processEnumerator, portEnumerator, handle, port] in
            do {
                guard try processEnumerator.isAlive(handle) else { return false }
                let ports = try portEnumerator.listeningTCPPorts(for: handle)
                return ports.contains(port)
            } catch ProcessInspectionError.processGone {
                return false
            }
        }

        return try await finishQuotaRead(
            quotaData: quotaData,
            serverKey: ServerKey(pid: handle.pid, startTimeMicros: handle.startTimeMicros, port: port),
            observation: observation,
            csrfToken: record.csrfToken,
            intent: intent,
            startedAt: startedAt,
            revalidate: revalidate
        )
    }

    private func nextObservation() -> UInt64 {
        contradiction.withLock { state in
            state.lastObservation += 1
            return state.lastObservation
        }
    }

    private func finishQuotaRead(
        quotaData: Data,
        serverKey: ServerKey,
        observation: UInt64,
        csrfToken: SecretString,
        intent: Intent,
        startedAt: ContinuousClock.Instant,
        revalidate: (@Sendable () throws -> Bool)?
    ) async throws -> ProviderReading {
        let rawReading = try AntigravityQuotaDecoder.decode(quotaData)
        let cacheHasUntouched = rawReading.windows.contains { $0.resetsAt == nil }
        let held: ReadFailure? = contradiction.withLock { state in
            if !cacheHasUntouched {
                if let existing = state.entries[serverKey] {
                    if observation > existing.observation {
                        state.entries[serverKey] = ContradictionEntry(observation: observation, failure: nil)
                    }
                } else {
                    state.entries[serverKey] = ContradictionEntry(observation: observation, failure: nil)
                }
                return nil
            }
            return state.entries[serverKey]?.failure
        }
        let effectiveReading: ProviderReading
        do {
            effectiveReading = try await loopbackClient.applyForcedRefreshIfNeeded(
                cachedReading: rawReading,
                serverStartedThisRead: false,
                port: serverKey.port,
                csrfToken: csrfToken,
                intent: intent,
                now: wallClock.now,
                startedAt: startedAt,
                contradictedBy: held,
                onDiagnostic: onDiagnostic,
                revalidate: revalidate
            )
        } catch let forced as AntigravityForcedRefreshFailure {
            switch forced.failure {
            case .invalidPayload, .unsupportedPayload:
                // A replay sends no forced request, so it is not new evidence (Codex re-review, F1 residual).
                if cacheHasUntouched && !forced.replayedHeldRejection {
                    contradiction.withLock { state in
                        if let existing = state.entries[serverKey] {
                            if observation >= existing.observation {
                                state.entries[serverKey] = ContradictionEntry(observation: observation, failure: forced.failure)
                            }
                        } else {
                            state.entries[serverKey] = ContradictionEntry(observation: observation, failure: forced.failure)
                        }
                    }
                }
            default:
                break
            }
            throw forced
        }
        return ProviderReading(
            windows: effectiveReading.windows,
            pools: effectiveReading.pools,
            respondingSource: RespondingSource(id: sourceID, displayName: sourceDisplayName),
            withheld: effectiveReading.withheld
        )
    }

    private static func discoveryErrorMessage(_ error: AntigravityDiscoveryFileError) -> String {
        switch error {
        case .untrustedDirectory:
            return "Antigravity discovery directory untrusted"
        case .directoryUnreadable(let code):
            return "Antigravity discovery directory unreadable: errno \(code)"
        case .tooManyFiles:
            return "Antigravity discovery directory has too many files"
        case .rejectedFile(let rejection):
            return "Antigravity discovery file rejected: \(rejection.rawValue)"
        case .duplicateRecord:
            return "Antigravity discovery records conflict"
        }
    }
}
