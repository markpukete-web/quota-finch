import Foundation
import UsageBarDomain

public protocol AntigravityLoopbackClient: Sendable {
    func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool
    func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data
    func retrieveUserQuotaSummary(
        port: Int,
        csrfToken: SecretString?,
        onNetworkErrorCode: (@Sendable (Int) -> Void)?
    ) async throws -> Data
    func retrieveUserQuotaSummary(
        port: Int,
        csrfToken: SecretString?,
        onNetworkErrorCode: (@Sendable (Int) -> Void)?,
        onHTTPStatus: (@Sendable (Int) -> Void)?
    ) async throws -> Data
    func refreshUserQuotaSummary(
        port: Int,
        csrfToken: SecretString?
    ) async throws -> Data?
}

extension AntigravityLoopbackClient {
    public func refreshUserQuotaSummary(
        port: Int,
        csrfToken: SecretString?
    ) async throws -> Data? {
        nil
    }

    public func retrieveUserQuotaSummary(
        port: Int,
        csrfToken: SecretString?,
        onNetworkErrorCode: (@Sendable (Int) -> Void)?
    ) async throws -> Data {
        try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken)
    }

    public func retrieveUserQuotaSummary(
        port: Int,
        csrfToken: SecretString?,
        onNetworkErrorCode: (@Sendable (Int) -> Void)?,
        onHTTPStatus: (@Sendable (Int) -> Void)?
    ) async throws -> Data {
        try await retrieveUserQuotaSummary(
            port: port,
            csrfToken: csrfToken,
            onNetworkErrorCode: onNetworkErrorCode
        )
    }
}

/// Composite usage reader for Antigravity, multiplexing across configured sources.
///
/// Precedence order:
/// 1. Antigravity.app language server (`AntigravityLoopbackSource`)
/// 2. Owned `agy` child (`AgyChildSource`)
///
/// Applies the Decision 7 reducer:
/// - Success returns immediately.
/// - `.unavailable(.providerNotRunning)` is treated as absence.
/// - The highest-precedence non-absence failure is reported if no source succeeds.
/// - Cancellation short-circuits immediately.
/// - `AntigravityForcedRefreshFailure` stops traversal; its failure takes its place in the order above.
public final class AntigravityUsageReader: UsageReader, Sendable {
    public static let defaultExecutablePath = "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
    public static let geminiPoolID = try! QuotaPool(validating: "gemini")

    public let descriptor: ReaderDescriptor
    // Internal, not private: ProductionGraphTests checks which loopback client each Antigravity path got.
    let sources: [any AntigravitySource]

    public static let defaultDescriptor = try! ReaderDescriptor(
        provider: .antigravity,
        presentation: ProviderPresentation(
            displayName: "Antigravity",
            compactLabel: "AG",
            accessibilityName: "Antigravity",
            corePool: geminiPoolID,
            // In every saved reply from a paid account the 5h bucket is there even when nobody has used it.
            // So an absent one is not an idle session, and "No active session" would claim a limit the reply did not
            // name. "Not reported" is all the app knows (31 Dec 2026).
            showsInactiveSessionWhenAbsent: false
        ),
        source: try! SourceID(validating: "antigravity.local.quota-summary"),
        sourceDisplayName: "Antigravity Language Server",
        cost: .free,
        pollInterval: 300,
        minimumInterval: 5,
        retainsLastGoodOnFailure: false
    )

    public init(
        sources: [any AntigravitySource],
        descriptor: ReaderDescriptor = AntigravityUsageReader.defaultDescriptor
    ) {
        self.sources = sources
        self.descriptor = descriptor
    }

    public func read(intent: Intent = .scheduled) async throws -> ProviderReading {
        try Task.checkCancellation()

        let startedAt = ContinuousClock.now
        var firstNonAbsenceFailure: ReadFailure?

        for source in sources {
            try Task.checkCancellation()

            do {
                let reading = try await source.read(intent: intent, startedAt: startedAt)
                return reading
            } catch is CancellationError {
                throw CancellationError()
            } catch let forced as AntigravityForcedRefreshFailure {
                // No further source: it would send a second forced request. The Decision 7 order still holds.
                if firstNonAbsenceFailure == nil {
                    firstNonAbsenceFailure = forced.failure
                }
                break
            } catch let failure as ReadFailure {
                switch failure {
                case .unavailable(let reason):
                    if case .providerNotRunning = reason {
                        // Absence failure: continue to next source
                        continue
                    } else {
                        // Non-absence failure
                        if firstNonAbsenceFailure == nil {
                            firstNonAbsenceFailure = failure
                        }
                    }
                default:
                    // Non-absence failure (.transport, .invalidPayload, .unsupportedPayload, etc.)
                    if firstNonAbsenceFailure == nil {
                        firstNonAbsenceFailure = failure
                    }
                }
            } catch {
                if firstNonAbsenceFailure == nil {
                    firstNonAbsenceFailure = .transport("Antigravity source failed: \(error)")
                }
            }
        }

        if let firstNonAbsenceFailure {
            throw firstNonAbsenceFailure
        }

        throw ReadFailure.unavailable(.providerNotRunning)
    }
}
