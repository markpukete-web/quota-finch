import Foundation
import UsageBarDomain
import UsageBarProviders

public final class ClaudeDesktopCollector: ClaudeDesktopCollecting, Sendable {
    /// Maximum allowed stdout bytes for runner output buffer (4 KiB).
    public static let stdoutCapBytes = 4096

    /// Maximum allowed stderr bytes for runner error output (1 KiB).
    public static let stderrCapBytes = 1024

    /// Process timeout for helper execution (15 seconds).
    /// Provides a 1-second margin above the helper's internal 14-second budget
    /// so the helper's internal alarm/deadline guards fire first.
    public static let runnerTimeoutSeconds: TimeInterval = 15

    private let resolver: any ClaudeDesktopHelperResolving
    private let runner: any SecurityProcessRunning

    public init(
        resolver: any ClaudeDesktopHelperResolving = ClaudeDesktopHelperResolver(),
        runner: any SecurityProcessRunning = DefaultSecurityProcessRunner(
            stdoutCap: stdoutCapBytes,
            stderrCap: stderrCapBytes
        )
    ) {
        self.resolver = resolver
        self.runner = runner
    }

    public func collect() async throws -> ClaudeDesktopHelperOutcome {
        let resolver = self.resolver
        let runner = self.runner
        let timeout = Self.runnerTimeoutSeconds

        // read(intent:) already runs on the cooperative pool as a coordinator
        // task-group child (UsageCoordinator.swift:170–179). Resolving the helper
        // binary and running the child are synchronous, so this Task.detached blocks
        // one cooperative thread for the runner's foreground budget — nominally up to
        // 18 s (15 s timeout + 1 s TERM + 1 s reap + 1 s drain). It does NOT move the
        // work off the pool; a detached task runs on the same pool. That hold was
        // reviewed and accepted on 2026-09-13 (plan, Review P2-4) against the existing
        // 3 s security-CLI precedent (SecurityCLICredentialSource.swift:944); a GCD
        // continuation would be the same size and was not preferred. The detached body
        // performs no cancellation checks because a detached task does not inherit
        // cancellation; the reader checks Task.isCancelled before and after awaiting.
        let output: SecurityExecutionOutput
        do {
            output = try await Task.detached {
                let helperURL = try resolver.resolveHelperExecutable()
                return try runner.run(
                    executableURL: helperURL,
                    arguments: ["--collect"],
                    timeout: timeout
                )
            }.value
        } catch {
            throw ClaudeDesktopIPC.mapRunnerError(error)
        }

        return try ClaudeDesktopIPC.decodeExecutionOutput(output)
    }
}
