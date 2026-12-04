import Foundation
import UsageBarDomain

public struct ClaudeDesktopHelperWindowPayload: Equatable, Sendable {
    public let id: String
    public let used: Double
    public let resetUnixSeconds: Double
    public let poolDisplayName: String?

    public init(id: String, used: Double, resetUnixSeconds: Double, poolDisplayName: String? = nil) {
        self.id = id
        self.used = used
        self.resetUnixSeconds = resetUnixSeconds
        self.poolDisplayName = poolDisplayName
    }
}

public enum ClaudeDesktopHelperOutcome: Equatable, Sendable {
    case success(
        windows: [ClaudeDesktopHelperWindowPayload],
        cloudCredit: CloudCredit,
        freeResets: FreeResets?,
        monthlySpend: MonthlySpend?,
        purchasedCredit: PurchasedCredit?
    )
    /// `detail` is set only for the two transport reasons and the six local SQLite reasons. It is always text the app
    /// writes itself: the transport formatter's sentence, or "SQLite <code>" from a number the helper sent.
    case failure(reason: String, retryAfterUnixSeconds: Double?, detail: String? = nil)
}

/// Narrow capability for collecting Claude Desktop usage.
/// The reader receives only this interface returning the closed outcome;
/// it never sees executable URLs, argument vectors, or process runners.
public protocol ClaudeDesktopCollecting: Sendable {
    func collect() async throws -> ClaudeDesktopHelperOutcome
}
