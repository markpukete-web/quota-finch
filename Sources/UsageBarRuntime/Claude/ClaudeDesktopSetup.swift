import Foundation
import Security
import UsageBarDomain
import UsageBarProviders

/// Outcome of one `--authorize` run. Mirrors the tokens the helper can emit in that mode one-to-one so
/// nothing is collapsed; `suppression-unavailable` is check-mode only (ClaudeDesktopAccessCore.swift:69–70)
/// and decodes as a protocol failure. `helperTimedOut` is exit 124 from the helper's own alarm. `protocolFailure` is any
/// stdout/exit/stderr combination that is not exactly the helper's contract (Codex C1, Codex 3b finding 1):
/// one line `<token> <status>`, empty stderr, exit 0 with status 0 for `accessible`, exit 1 with the exact
/// paired OSStatus for each failure token. A recognised word on stdout is never enough on its own.
public enum ClaudeDesktopSetupOutcome: Equatable, CaseIterable, Sendable {
    case accessible, missing, permissionRequired, declined, invalidData
    case interactionControlFailed, interactionRestoreFailed, other
    case helperTimedOut
    case protocolFailure

    /// Exit code the helper's contract requires for this token (ClaudeDesktopAccessCore.swift:19).
    var requiredExit: Int32 { self == .accessible ? 0 : 1 }

    /// The OSStatus the helper pairs with this token in --authorize (ClaudeDesktopAccessCore.swift:98–104).
    /// Zero-versus-nonzero alone let `declined -25300` decode as declined when the helper only ever pairs
    /// -25300 with `missing` (Codex 3b finding 1).
    func accepts(status: OSStatus) -> Bool {
        switch self {
        case .accessible, .invalidData: return status == 0
        case .missing: return status == errSecItemNotFound
        case .permissionRequired: return status == errSecAuthFailed || status == errSecInteractionNotAllowed
        case .declined: return status == errSecUserCanceled
        case .interactionControlFailed, .interactionRestoreFailed: return status != 0
        case .other:
            return status != 0 && ![errSecItemNotFound, errSecAuthFailed, errSecInteractionNotAllowed, errSecUserCanceled].contains(status)
        case .helperTimedOut, .protocolFailure: return false
        }
    }

    init?(token: String) {
        switch token {
        case "accessible": self = .accessible
        case "missing": self = .missing
        case "permission-required": self = .permissionRequired
        case "declined": self = .declined
        case "invalid-data": self = .invalidData
        case "interaction-control-failed": self = .interactionControlFailed
        case "interaction-restore-failed": self = .interactionRestoreFailed
        case "other": self = .other
        default: return nil
        }
    }
}

public protocol ClaudeDesktopSetupRunning: Sendable {
    func authorize() async throws -> ClaudeDesktopSetupOutcome
}

public final class ClaudeDesktopSetup: ClaudeDesktopSetupRunning, Sendable {
    /// Helper alarm is 180 s (ClaudeDesktopAccessCore.swift:13). The runner's deadline is a backstop,
    /// not an ordering guarantee: it starts before spawn (SecurityCLICredentialSource.swift:296–301)
    /// while the alarm starts inside runAccessCheck (ClaudeDesktopAccessCore.swift:65), so a slow
    /// spawn can let the runner TERM first. That case surfaces as a distinct runner timeout (§C),
    /// never as "could not start" (Codex C3).
    public static let runnerTimeoutSeconds: TimeInterval = 190

    private let resolver: any ClaudeDesktopHelperResolving
    private let runner: any SecurityProcessRunning

    /// A runner of its own: DefaultSecurityProcessRunner refuses concurrent runs (`.busy`), and a
    /// scheduled `--collect` must not be refused because a setup dialog is open, nor the reverse.
    public init(
        resolver: any ClaudeDesktopHelperResolving = ClaudeDesktopHelperResolver(),
        runner: any SecurityProcessRunning = DefaultSecurityProcessRunner(
            stdoutCap: ClaudeDesktopCollector.stdoutCapBytes,
            stderrCap: ClaudeDesktopCollector.stderrCapBytes
        )
    ) {
        self.resolver = resolver
        self.runner = runner
    }

    public func authorize() async throws -> ClaudeDesktopSetupOutcome {
        let resolver = self.resolver
        let runner = self.runner
        let timeout = Self.runnerTimeoutSeconds
        // Up to 190 s while the user reads a dialog: not a cooperative thread. A GCD global queue
        // behind a continuation, the alternative the collector's comment names for longer holds.
        let output: SecurityExecutionOutput = try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let helperURL = try resolver.resolveHelperExecutable()
                    cont.resume(returning: try runner.run(
                        executableURL: helperURL, arguments: ["--authorize"], timeout: timeout))
                } catch {
                    cont.resume(throwing: ClaudeDesktopIPC.mapRunnerError(error))
                }
            }
        }
        return Self.decode(output)
    }

    /// The helper's contract, checked in full (ClaudeDesktopAccessCore.swift:19, :98–101, :119–121):
    /// exit 124 wins outright; otherwise a normal exit, empty stderr, exactly one line
    /// `<token> <status>` followed by one newline, and exit/status consistent with the token.
    static func decode(_ output: SecurityExecutionOutput) -> ClaudeDesktopSetupOutcome {
        if case .exit(124) = output.termination { return .helperTimedOut }
        guard case .exit(let code) = output.termination, output.stderr.isEmpty else { return .protocolFailure }
        let text = String(decoding: output.stdoutData, as: UTF8.self)
        guard text.hasSuffix("\n"), !text.dropLast().contains("\n") else { return .protocolFailure }
        let parts = text.dropLast().split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 2, let status = Int32(parts[1]),
              parts[1] == String(status),
              let outcome = ClaudeDesktopSetupOutcome(token: String(parts[0])),
              code == outcome.requiredExit,
              outcome.accepts(status: status) else { return .protocolFailure }
        return outcome
    }
}
