import Foundation
import UsageBarProviders

/// Counts `collect()` calls and returns a fixed outcome. The only Desktop collector tests inject into
/// `ProductionGraph`; the real `ClaudeDesktopCollector` must never be constructed by a test.
final class CountingDesktopCollector: ClaudeDesktopCollecting, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0
    let outcome: ClaudeDesktopHelperOutcome

    init(outcome: ClaudeDesktopHelperOutcome) { self.outcome = outcome }

    var callCount: Int { lock.lock(); defer { lock.unlock() }; return _callCount }

    func collect() async throws -> ClaudeDesktopHelperOutcome {
        lock.lock(); _callCount += 1; lock.unlock()
        return outcome
    }
}
