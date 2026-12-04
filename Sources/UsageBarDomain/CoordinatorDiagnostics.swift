import Foundation

public enum DiagnosticReason: String, Equatable, Sendable {
    case stateSaveFailed
    case snapshotSaveFailed
    case timedOut
    case cancelled
    case providerUnavailable
    case authFailure
    case transport
    case payload
    case unknown
    /// A child could not be proved dead during cleanup, so its ownership record was kept.
    /// Distinct from `transport` on purpose: this is not a failed read, it is a process that may
    /// still be running. Nine orphaned agy processes went unnoticed for 26 hours on 2026-09-02
    /// because nothing was written at all.
    case cleanupFailed
    /// Running processes matching the provider binary were observed at startup without an ownership
    /// record. They were not launched or supervised by this session, so no cleanup or termination
    /// was attempted.
    case unrecordedProcessDetected
    /// Usage sample recording failed to persist a completed read to disk.
    /// Without it, a failed write would leave a History gap that looks exactly like the Mac being asleep.
    case sampleWriteFailed
    /// A provider off or on transition could not be appended to `provider-switches.jsonl`. The switch still
    /// applied. Distinct from `sampleWriteFailed`: History would later draw that stretch wrongly, not as a gap.
    case switchRecordWriteFailed
}

public enum CoordinatorDiagnosticEvent: Equatable, Sendable {
    case failure(ProviderID, reason: DiagnosticReason, detail: String?)
    case rateLimited(ProviderID, until: Date)
    case automaticReadAdmission(ProviderID, intent: Intent, allowed: Bool)

    public static func failure(_ provider: ProviderID, reason: DiagnosticReason) -> CoordinatorDiagnosticEvent {
        .failure(provider, reason: reason, detail: nil)
    }
}

public protocol CoordinatorDiagnostics: Sendable {
    func record(_ event: CoordinatorDiagnosticEvent)
}

public final class RecordingDiagnostics: CoordinatorDiagnostics, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [CoordinatorDiagnosticEvent] = []

    public init() {}

    public var events: [CoordinatorDiagnosticEvent] {
        lock.lock()
        defer { lock.unlock() }
        return _events
    }

    public func record(_ event: CoordinatorDiagnosticEvent) {
        lock.lock()
        defer { lock.unlock() }
        _events.append(event)
    }
}
