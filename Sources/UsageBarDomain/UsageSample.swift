import Foundation

public protocol UsageSampleLog: Sendable {
    func append(_ sample: UsageSample) throws
}

public final class InMemoryUsageSampleLog: UsageSampleLog, @unchecked Sendable {
    private let lock = NSLock()
    private var _samples: [UsageSample] = []
    public let throwing: (any Error)?

    public init() {
        self.throwing = nil
    }

    public init(throwing: (any Error)?) {
        self.throwing = throwing
    }

    public var samples: [UsageSample] {
        lock.lock(); defer { lock.unlock() }
        return _samples
    }

    public func append(_ sample: UsageSample) throws {
        lock.lock(); defer { lock.unlock() }
        if let error = throwing {
            throw error
        }
        _samples.append(sample)
    }
}

/// A single recorded usage reading or read failure.
///
/// The v1 on-disk format is frozen by the golden fixture in `Tests/Fixtures/usage-samples-v1.jsonl`.
/// If a change to `ProviderSnapshot`, `ProviderReading`, or `UsageWindow` breaks that fixture test,
/// bump `v` and add a v1 decoder in the same change. Months of lines must stay readable.
public struct UsageSample: Codable, Sendable, Equatable {
    public static let liveOutcome = "live"

    public let v: Int
    public let t: Date
    public let provider: ProviderID
    public let outcome: String
    public let snapshot: ProviderSnapshot?

    public init(
        v: Int = 1,
        t: Date,
        provider: ProviderID,
        outcome: String,
        snapshot: ProviderSnapshot? = nil
    ) {
        self.v = v
        self.t = t
        self.provider = provider
        self.outcome = outcome
        self.snapshot = snapshot
    }

    /// Pure and total mapping from an error to a stable failure outcome token.
    ///
    /// Distinct failure kinds preserve their identity so the recording file distinguishes
    /// them without free text. Colon separator prevents token collision with
    /// `ForbiddenOperationTests` spawn-failure inspection.
    public static func outcome(for error: any Error) -> String {
        if error is TimeoutError {
            return "timedOut"
        }
        if error is CancellationError {
            return "cancelled"
        }
        if let readFailure = error as? ReadFailure {
            switch readFailure {
            case .unavailable(let unavail):
                switch unavail {
                case .providerNotRunning:
                    return "unavailable:providerNotRunning"
                case .credentialMissing:
                    return "unavailable:credentialMissing"
                case .endpointNotFound:
                    return "unavailable:endpointNotFound"
                case .authorizationNeededNotAsked:
                    return "unavailable:authorizationNeededNotAsked"
                case .providerBinaryMissing:
                    return "unavailable:providerBinaryMissing"
                case .providerSpawnFailed(_):
                    return "unavailable:providerSpawnFailed"
                case .providerNotReady:
                    return "unavailable:providerNotReady"
                case .authorizationDeclined:
                    return "unavailable:authorizationDeclined"
                case .credentialUnreadable:
                    return "unavailable:credentialUnreadable"
                }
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
            }
        }
        return "unknown"
    }
}
