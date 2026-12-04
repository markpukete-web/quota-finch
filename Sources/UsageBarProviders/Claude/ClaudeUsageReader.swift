import Foundation
import UsageBarDomain

public struct ClaudeUsageResponse: Sendable {
    public let status: Int
    public let body: Data
    /// Absolute, already parsed from Retry-After. Absent when the header was
    /// missing or unparseable — the reader then applies its own fallback.
    public let retryAfter: Date?

    public init(status: Int, body: Data, retryAfter: Date? = nil) {
        self.status = status
        self.body = body
        self.retryAfter = retryAfter
    }
}

public protocol ClaudeUsageTransport: Sendable {
    func getUsage(bearer: SecretString) async throws -> ClaudeUsageResponse
}

private final class RejectedFingerprintStore: @unchecked Sendable {
    private struct Record {
        let fingerprint: CredentialFingerprint
        var bypassSpent: Bool
    }

    private let lock = NSLock()
    private var rejected: Record?

    /// Checks if a read with the given intent should be suppressed.
    /// Does not mutate bypassSpent.
    /// If an observed fingerprint differs from the recorded one, clears the stale record and returns false.
    func shouldSuppress(fingerprint: CredentialFingerprint, intent: Intent) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let record = rejected else {
            return false
        }

        guard record.fingerprint == fingerprint else {
            rejected = nil
            return false
        }

        switch intent {
        case .scheduled, .wake:
            return true
        case .userInitiated:
            return record.bypassSpent
        }
    }

    func recordRejection(_ fingerprint: CredentialFingerprint, intent: Intent) {
        lock.lock()
        defer { lock.unlock() }
        rejected = Record(
            fingerprint: fingerprint,
            bypassSpent: intent == .userInitiated
        )
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        rejected = nil
    }
}

public final class ClaudeUsageReader: UsageReader, Sendable {
    public let descriptor: ReaderDescriptor
    private let credentialSource: any ReadOnlyCredentialSource
    private let transport: any ClaudeUsageTransport
    private let clock: any WallClock
    private let rejectedStore = RejectedFingerprintStore()

    public static let defaultDescriptor = try! ReaderDescriptor(
        provider: .claude,
        presentation: ProviderPresentation(
            displayName: "Claude",
            compactLabel: "CL",
            accessibilityName: "Claude",
            corePool: ClaudeUsageDecoder.subscriptionPoolID
        ),
        source: try! SourceID(validating: "claude.oauth.usage"),
        sourceDisplayName: "Claude OAuth",
        cost: .free,
        pollInterval: 300,
        minimumInterval: 30
    )

    public init(
        credentialSource: any ReadOnlyCredentialSource,
        transport: any ClaudeUsageTransport,
        clock: any WallClock = SystemWallClock()
    ) {
        self.descriptor = ClaudeUsageReader.defaultDescriptor
        self.credentialSource = credentialSource
        self.transport = transport
        self.clock = clock
    }

    public func read() async throws -> ProviderReading {
        try await read(intent: .scheduled)
    }

    public func read(intent: Intent) async throws -> ProviderReading {
        // A read cancelled because Claude was switched off observes no credential and sends no request.
        // The coordinator would discard the result anyway; these checks stop the account work itself
        // (v1.3 Settings, 4 Nov 2026).
        try Task.checkCancellation()
        let obsA: ObservedAccessCredential
        do {
            obsA = try credentialSource.currentCredential(intent: intent)
        } catch let failure as ReadFailure {
            throw failure
        } catch {
            throw ReadFailure.transport("Credential source failed")
        }

        if rejectedStore.shouldSuppress(fingerprint: obsA.fingerprint, intent: intent) {
            throw ReadFailure.authenticationRequired(remedy: "Sign in with Claude Code")
        }

        let responseA = try await transport.getUsage(bearer: obsA.accessToken)
        return try await handleResponse(responseA, initialObservation: obsA, intent: intent)
    }

    private func handleResponse(
        _ response: ClaudeUsageResponse,
        initialObservation: ObservedAccessCredential,
        intent: Intent
    ) async throws -> ProviderReading {
        switch response.status {
        case 200:
            rejectedStore.clear()
            return try ClaudeUsageDecoder.decode(response.body)

        case 401:
            // 401 Rule: Take atomic observation B.
            try Task.checkCancellation()
            let obsB: ObservedAccessCredential
            do {
                obsB = try credentialSource.currentCredential(intent: intent)
            } catch let failure as ReadFailure {
                rejectedStore.recordRejection(initialObservation.fingerprint, intent: intent)
                throw failure
            } catch {
                rejectedStore.recordRejection(initialObservation.fingerprint, intent: intent)
                throw ReadFailure.authenticationRequired(remedy: "Sign in with Claude Code")
            }

            // Retry once, only when B.fingerprint != A.fingerprint
            guard obsB.fingerprint != initialObservation.fingerprint else {
                rejectedStore.recordRejection(initialObservation.fingerprint, intent: intent)
                throw ReadFailure.authenticationRequired(remedy: "Sign in with Claude Code")
            }

            try Task.checkCancellation()
            let responseB = try await transport.getUsage(bearer: obsB.accessToken)
            switch responseB.status {
            case 200:
                rejectedStore.clear()
                return try ClaudeUsageDecoder.decode(responseB.body)
            case 401, 403:
                rejectedStore.recordRejection(obsB.fingerprint, intent: intent)
                throw ReadFailure.authenticationRequired(remedy: "Sign in with Claude Code")
            case 429:
                let deadline = responseB.retryAfter ?? clock.now.addingTimeInterval(300)
                throw ReadFailure.rateLimited(until: deadline)
            default:
                throw ReadFailure.transport("HTTP \(responseB.status)")
            }

        case 403:
            // 403 means refused: no second observation, no retry
            rejectedStore.recordRejection(initialObservation.fingerprint, intent: intent)
            throw ReadFailure.authenticationRequired(remedy: "Sign in with Claude Code")

        case 429:
            let deadline = response.retryAfter ?? clock.now.addingTimeInterval(300)
            throw ReadFailure.rateLimited(until: deadline)

        default:
            throw ReadFailure.transport("HTTP \(response.status)")
        }
    }
}
