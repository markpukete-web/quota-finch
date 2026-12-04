import Foundation

public struct FlightToken: Hashable, Sendable {
    public let id: UInt64

    public init(id: UInt64) {
        self.id = id
    }
}

public enum ProviderStatus: Sendable, Equatable {
    case idle
    case refreshing
    case live
    case unavailable(Unavailability)
    case authenticationRequired(remedy: String)
    case rateLimited(until: Date)
    case failed(String)

    public var isDiagnosticFailure: Bool {
        switch self {
        case .unavailable, .authenticationRequired, .rateLimited, .failed:
            return true
        case .idle, .refreshing, .live:
            return false
        }
    }
}

public enum Intent: Sendable, Equatable {
    case scheduled
    case userInitiated
    case wake
}

public struct ProviderState: Sendable, Equatable {
    public var lastGood: ProviderSnapshot? {
        didSet {
            if let lastGood { lastSuccess = ProviderSuccessRecord(lastGood) }
        }
    }
    public var status: ProviderStatus
    public var nextAttemptAt: Date?
    public var notBefore: Date?
    public var lastAttempt: Date?
    public var lastCompleted: Date?
    public var consecutiveFailures: Int
    public var flight: FlightToken?
    public var hasConsumedAuthRecovery: Bool
    public var lastFailure: ProviderFailureRecord? = nil
    /// When the last good read completed, and from which source. A provider that withdraws its numbers on failure
    /// (`retainsLastGoodOnFailure: false`, Antigravity) clears `lastGood` but keeps this: the numbers may be wrong
    /// after a failure, the time of the last good read is not. Added after Mark's 7 Oct 2026 screenshots, Wi-Fi off,
    /// where the Antigravity card had lost its "Last successful read" line. In memory only, so a restart loses it for
    /// a provider that restores no snapshot (`UsageCoordinator.swift:54-71`); persisting it needs its own plan.
    public private(set) var lastSuccess: ProviderSuccessRecord?

    public init(
        lastGood: ProviderSnapshot? = nil,
        status: ProviderStatus = .idle,
        nextAttemptAt: Date? = nil,
        notBefore: Date? = nil,
        lastAttempt: Date? = nil,
        lastCompleted: Date? = nil,
        consecutiveFailures: Int = 0,
        flight: FlightToken? = nil,
        hasConsumedAuthRecovery: Bool = false,
        lastFailure: ProviderFailureRecord? = nil
    ) {
        self.lastGood = lastGood
        self.lastSuccess = lastGood.map(ProviderSuccessRecord.init)
        self.status = status
        self.nextAttemptAt = nextAttemptAt
        self.notBefore = notBefore
        self.lastAttempt = lastAttempt
        self.lastCompleted = lastCompleted
        self.consecutiveFailures = consecutiveFailures
        self.flight = flight
        self.hasConsumedAuthRecovery = hasConsumedAuthRecovery
        self.lastFailure = lastFailure
    }

    public var isRefreshing: Bool {
        flight != nil || status == .refreshing
    }

    /// The latest completed read failed with no usable HTTP answer: status `.failed` and cause `.transport`.
    /// Both are required: a reader cancellation completes as `.idle` and keeps the older record (3 Oct 2026, wake retry).
    public var isCurrentTransportFailure: Bool {
        if case .failed = status, lastFailure?.cause == .transport { return true }
        return false
    }

    public func pollingState(for provider: ProviderID) -> ProviderPollingState {
        ProviderPollingState(
            provider: provider,
            nextAttemptAt: nextAttemptAt,
            notBefore: notBefore,
            lastAttempt: lastAttempt,
            consecutiveFailures: consecutiveFailures
        )
    }

    public init(from pollingState: ProviderPollingState, lastGood: ProviderSnapshot? = nil) {
        self.lastGood = lastGood
        self.lastSuccess = lastGood.map(ProviderSuccessRecord.init)
        self.status = .idle
        self.nextAttemptAt = pollingState.nextAttemptAt
        self.notBefore = pollingState.notBefore
        self.lastAttempt = pollingState.lastAttempt
        self.consecutiveFailures = pollingState.consecutiveFailures
        self.flight = nil
        self.hasConsumedAuthRecovery = false
    }
}

public struct ProviderSuccessRecord: Sendable, Equatable {
    public let at: Date
    public let sourceDisplayName: String

    public init(at: Date, sourceDisplayName: String) {
        self.at = at
        self.sourceDisplayName = sourceDisplayName
    }

    init(_ snapshot: ProviderSnapshot) {
        self.init(at: snapshot.readAt, sourceDisplayName: snapshot.sourceDisplayName)
    }
}

public enum ProviderFailureCause: Sendable, Equatable {
    case unavailable(Unavailability)
    case authenticationRequired(remedy: String)
    case rateLimited(until: Date)
    case transport
    case invalidPayload
    case unsupportedPayload
    case timedOut
    case unknown
}

public struct ProviderFailureRecord: Sendable, Equatable {
    public let at: Date
    public let cause: ProviderFailureCause
    public let detail: String

    public init(at: Date, cause: ProviderFailureCause, detail: String) {
        self.at = at
        self.cause = cause
        self.detail = detail
    }

    public static func make(error: any Error, at: Date) -> ProviderFailureRecord? {
        if error is CancellationError {
            return nil
        }
        if error is TimeoutError {
            return ProviderFailureRecord(at: at, cause: .timedOut, detail: "Request timed out")
        }
        if let failure = error as? ReadFailure {
            switch failure {
            case .unavailable(let unavail):
                return ProviderFailureRecord(at: at, cause: .unavailable(unavail), detail: unavailabilityDetailText(unavail))
            case .authenticationRequired(let remedy):
                return ProviderFailureRecord(at: at, cause: .authenticationRequired(remedy: remedy), detail: remedy)
            case .rateLimited(let until):
                return ProviderFailureRecord(at: at, cause: .rateLimited(until: until), detail: "Rate limited until \(ISO8601DateFormatter().string(from: until))")
            case .transport(let msg):
                return ProviderFailureRecord(at: at, cause: .transport, detail: msg)
            case .invalidPayload(let msg):
                return ProviderFailureRecord(at: at, cause: .invalidPayload, detail: msg)
            case .unsupportedPayload(let msg):
                return ProviderFailureRecord(at: at, cause: .unsupportedPayload, detail: msg)
            }
        }
        let unknownMsg = unknownErrorDetailText(error)
        return ProviderFailureRecord(at: at, cause: .unknown, detail: unknownMsg)
    }

    public static func unknownErrorDetailText(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }

    public static func unavailabilityDetailText(_ unavail: Unavailability) -> String {
        switch unavail {
        case .providerNotRunning:
            return "provider not running"
        case .credentialMissing:
            return "credential missing"
        case .endpointNotFound:
            return "endpoint not found"
        case .authorizationNeededNotAsked:
            return "authorisation needed, not asked"
        case .providerBinaryMissing:
            return "provider binary missing"
        case .providerSpawnFailed(let message):
            return message
        case .providerNotReady:
            return "provider not ready"
        case .authorizationDeclined:
            return "keychain access denied"
        case .credentialUnreadable:
            return "credential absent or keychain search failed"
        }
    }
}

