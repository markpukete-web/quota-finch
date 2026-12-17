import Foundation
import UsageBarDomain

public struct CodexUsageResponse: Sendable {
    public let status: Int
    public let body: Data
    /// Absolute, already parsed from Retry-After. Absent when the header was
    /// missing or unparseable.
    public let retryAfter: Date?

    public init(status: Int, body: Data, retryAfter: Date? = nil) {
        self.status = status
        self.body = body
        self.retryAfter = retryAfter
    }
}

public protocol CodexUsageTransport: Sendable {
    func getUsage(bearer: SecretString, accountID: SecretString) async throws -> CodexUsageResponse
    func getResetCredits(bearer: SecretString, accountID: SecretString) async throws -> CodexUsageResponse
}

public final class CodexUsageReader: UsageReader, Sendable {
    public let descriptor: ReaderDescriptor
    private let credentialSource: any CodexCredentialSource
    private let transport: any CodexUsageTransport
    private let clock: any WallClock
    /// Receives the decoder's `[CODEX-D1]` line, with the time the response arrived added. Plan
    /// docs/superpowers/plans/2026-12-16-codex-d1-miss-record.md.
    private let onDiagnostic: @Sendable (String) -> Void

    public static let defaultDescriptor = try! ReaderDescriptor(
        provider: .codex,
        presentation: ProviderPresentation(
            displayName: "Codex",
            compactLabel: "CX",
            accessibilityName: "Codex",
            corePool: CodexUsageDecoder.subscriptionPoolID,
            showsInactiveSessionWhenAbsent: false
        ),
        source: try! SourceID(validating: "codex.oauth.usage"),
        sourceDisplayName: "Codex OAuth",
        cost: .free,
        pollInterval: 300,
        minimumInterval: 30
    )

    public init(
        credentialSource: any CodexCredentialSource,
        transport: any CodexUsageTransport,
        clock: any WallClock = SystemWallClock(),
        onDiagnostic: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.descriptor = CodexUsageReader.defaultDescriptor
        self.credentialSource = credentialSource
        self.transport = transport
        self.clock = clock
        self.onDiagnostic = onDiagnostic
    }

    public func read() async throws -> ProviderReading {
        try await read(intent: .scheduled)
    }

    public func read(intent: Intent) async throws -> ProviderReading {
        try await read(intent: intent, startedAt: ContinuousClock.now)
    }

    internal func read(intent: Intent, startedAt: ContinuousClock.Instant) async throws -> ProviderReading {
        try Task.checkCancellation()

        let obsA: CodexCredentialObservation
        do {
            obsA = try credentialSource.currentCredential(intent: intent)
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as ReadFailure {
            throw failure
        } catch {
            throw ReadFailure.transport("Credential source failed")
        }

        try Task.checkCancellation()

        let responseA = try await transport.getUsage(bearer: obsA.accessToken, accountID: obsA.accountID)
        let receivedA = clock.now
        try Task.checkCancellation()

        switch responseA.status {
        case 200:
            return try await readingWithFreeResets(
                responseA,
                receivedAt: receivedA,
                observation: obsA,
                startedAt: startedAt
            )

        case 401, 403:
            // On 401 or 403, take exactly one new atomic observation B
            let obsB: CodexCredentialObservation
            do {
                obsB = try credentialSource.currentCredential(intent: intent)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ReadFailure.authenticationRequired(remedy: "Open Codex to sign in, then refresh.")
            }

            let aFingerprint = CredentialFingerprint(of: obsA.accessToken)
            let bFingerprint = CredentialFingerprint(of: obsB.accessToken)

            // Retry exactly once only when B.accessTokenFingerprint != A.accessTokenFingerprint
            guard aFingerprint != bFingerprint else {
                throw ReadFailure.authenticationRequired(remedy: "Open Codex to sign in, then refresh.")
            }

            try Task.checkCancellation()
            let responseB = try await transport.getUsage(bearer: obsB.accessToken, accountID: obsB.accountID)
            let receivedB = clock.now
            try Task.checkCancellation()

            if responseB.status == 200 {
                return try await readingWithFreeResets(
                    responseB,
                    receivedAt: receivedB,
                    observation: obsB,
                    startedAt: startedAt
                )
            } else if responseB.status == 401 || responseB.status == 403 {
                throw ReadFailure.authenticationRequired(remedy: "Open Codex to sign in, then refresh.")
            } else {
                return try await handleResponse(
                    responseB,
                    receivedAt: receivedB,
                    observation: obsB,
                    startedAt: startedAt
                )
            }

        case 429:
            guard let deadline = responseA.retryAfter else {
                throw ReadFailure.invalidPayload("codex rate limit deadline unusable")
            }
            throw ReadFailure.rateLimited(until: deadline)

        default:
            throw ReadFailure.transport("HTTP \(responseA.status)")
        }
    }

    private func readingWithFreeResets(
        _ response: CodexUsageResponse,
        receivedAt: Date,
        observation: CodexCredentialObservation,
        startedAt: ContinuousClock.Instant
    ) async throws -> ProviderReading {
        let expectedScope = CredentialFingerprint(of: observation.accountID)
        // The arrival time, stamped where the capture tool stamps its captures, lets the line repeat the 15 Dec
        // rounding check (scratch/codex-d1-capture-2026-12-15/FINDINGS.md, section 6).
        let arrival = String(format: "%.3f", receivedAt.timeIntervalSince1970)
        let reading = try CodexUsageDecoder.decode(
            response.body,
            expectedAccountScope: expectedScope,
            onDiagnostic: { line in onDiagnostic("\(line) received_at=\(arrival)") }
        )
        // A resets failure never fails the reading (MULTI-PROVIDER-DESIGN.md:645).
        let freeResets = try await readFreeResets(observation: observation, startedAt: startedAt)
        return ProviderReading(
            windows: reading.windows,
            pools: reading.pools,
            respondingSource: reading.respondingSource,
            credits: reading.credits,
            freeResets: freeResets
        )
    }

    /// Measured on ContinuousClock, the watchdog's time domain, to leave room in the coordinator's 20 s budget
    /// (9 Oct 2026; copies Antigravity's maxForceRefreshAge guard). Best effort, not a bound.
    private static let maxUsageReadAge: Duration = .seconds(10)

    private static func mapFailureToUnreadable(_ failure: ReadFailure) -> FreeResets {
        switch failure {
        case .transport(let detail), .invalidPayload(let detail), .unsupportedPayload(let detail):
            return .unreadable(detail)
        default:
            return .unreadable("Unexpected error")
        }
    }

    internal func readFreeResets(
        observation: CodexCredentialObservation,
        startedAt: ContinuousClock.Instant
    ) async throws -> FreeResets {
        try Task.checkCancellation()

        if ContinuousClock.now - startedAt >= CodexUsageReader.maxUsageReadAge {
            return .unreadable("Skipped: usage read took 10 s or more")
        }

        let response: CodexUsageResponse
        do {
            response = try await transport.getResetCredits(bearer: observation.accessToken, accountID: observation.accountID)
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            if error is CancellationError {
                throw error
            }
            if let failure = error as? ReadFailure {
                return CodexUsageReader.mapFailureToUnreadable(failure)
            }
            return .unreadable("Unexpected error")
        }

        try Task.checkCancellation()

        guard response.status == 200 else {
            return .unreadable("HTTP \(response.status)")
        }

        do {
            return try CodexResetCreditsDecoder.decode(response.body)
        } catch let failure as ReadFailure {
            return CodexUsageReader.mapFailureToUnreadable(failure)
        } catch {
            return .unreadable("Unexpected error")
        }
    }

    private func handleResponse(
        _ response: CodexUsageResponse,
        receivedAt: Date,
        observation: CodexCredentialObservation,
        startedAt: ContinuousClock.Instant
    ) async throws -> ProviderReading {
        switch response.status {
        case 200:
            return try await readingWithFreeResets(
                response,
                receivedAt: receivedAt,
                observation: observation,
                startedAt: startedAt
            )

        case 401, 403:
            throw ReadFailure.authenticationRequired(remedy: "Open Codex to sign in, then refresh.")

        case 429:
            guard let deadline = response.retryAfter else {
                throw ReadFailure.invalidPayload("codex rate limit deadline unusable")
            }
            throw ReadFailure.rateLimited(until: deadline)

        default:
            throw ReadFailure.transport("HTTP \(response.status)")
        }
    }
}
