import Foundation

public enum DenialReason: Equatable, Sendable {
    case inFlight
    case backoff(until: Date)
    case rateLimited(until: Date)
    case minimumInterval(until: Date)
    case automaticReadsPaused
    /// Mark switched this provider off in Settings. Distinct from `automaticReadsPaused`: that is a
    /// temporary system state and clears itself, this holds until he switches the provider back on
    /// (v1.3 design, "Anti-goals", 4 Nov 2026).
    case providerOff
}

public enum AttemptDecision: Equatable, Sendable {
    case allow(clearingGenericBackoff: Bool, resettingFailureCount: Bool)
    case deny(DenialReason)
}

public enum FailureSchedulingEffect: Equatable, Sendable {
    case exponentialBackoff
    case providerDeadline(Date)
    case normalCadence
    case cancelled
    case timedOut
}

public enum AdmissionPolicy {
    public static let transportFailureRefreshFloor: TimeInterval = 5

    public static func evaluate(
        state: ProviderState,
        descriptor: ReaderDescriptor,
        intent: Intent,
        now: Date
    ) -> AttemptDecision {
        if state.isRefreshing {
            return .deny(.inFlight)
        }

        if let notBefore = state.notBefore, notBefore > now {
            return .deny(.rateLimited(until: notBefore))
        }

        if let lastAttempt = state.lastAttempt, descriptor.minimumInterval > 0 {
            if lastAttempt <= now {
                // A press during a network failure asks for the retry the 30 s floor withholds;
                // the request usually never reached the metered endpoint. 5 s still stops a
                // double-click sending two. The notBefore check above is evaluated first.
                // Mark's decision, 3 Oct 2026 (wake retry plan).
                let floor = (intent == .userInitiated && state.isCurrentTransportFailure)
                    ? min(descriptor.minimumInterval, AdmissionPolicy.transportFailureRefreshFloor)
                    : descriptor.minimumInterval
                let floorDeadline = lastAttempt.addingTimeInterval(floor)
                if floorDeadline > now {
                    let isAuthorisationAttempt: Bool
                    switch state.status {
                    case .unavailable(.authorizationNeededNotAsked):
                        isAuthorisationAttempt = (intent == .userInitiated)
                    case .authenticationRequired:
                        isAuthorisationAttempt = (intent == .userInitiated && !state.hasConsumedAuthRecovery)
                    default:
                        isAuthorisationAttempt = false
                    }
                    if !isAuthorisationAttempt {
                        return .deny(.minimumInterval(until: floorDeadline))
                    }
                }
            }
        }

        if intent == .wake, let lastCompleted = state.lastCompleted, descriptor.minimumInterval > 0 {
            if lastCompleted <= now {
                let floorDeadline = lastCompleted.addingTimeInterval(descriptor.minimumInterval)
                if floorDeadline > now {
                    return .deny(.minimumInterval(until: floorDeadline))
                }
            }
        }

        if let nextAttemptAt = state.nextAttemptAt, nextAttemptAt > now {
            if intent == .userInitiated {
                return .allow(clearingGenericBackoff: true, resettingFailureCount: true)
            } else if intent == .wake {
                // Wake reads do not clear generic backoff or advance the ramp (3 Oct 2026, wake retry).
                return .allow(clearingGenericBackoff: false, resettingFailureCount: false)
            } else {
                return .deny(.backoff(until: nextAttemptAt))
            }
        }

        return .allow(clearingGenericBackoff: false, resettingFailureCount: false)
    }
}

public enum FailurePolicy {
    public static func effect(for failure: ReadFailure) -> FailureSchedulingEffect {
        switch failure {
        case .rateLimited(let until):
            return .providerDeadline(until)
        case .unavailable, .authenticationRequired:
            return .normalCadence
        case .transport, .invalidPayload, .unsupportedPayload:
            return .exponentialBackoff
        }
    }

    public static func nextBackoffDeadline(
        baseInterval: TimeInterval,
        consecutiveFailures: Int,
        maxDelay: TimeInterval = 1800,
        now: Date
    ) -> Date {
        let failures = max(1, consecutiveFailures)
        let exponent = min(failures - 1, 30)
        let multiplier = Double(1 << exponent)
        let delay = min(baseInterval * multiplier, maxDelay)
        return now.addingTimeInterval(delay)
    }

    public static func startupTransportRetryDelay(consecutiveFailures: Int) -> TimeInterval? {
        switch consecutiveFailures {
        case 1:
            return 5.0
        case 2:
            return 10.0
        case 3:
            return 20.0
        default:
            return nil
        }
    }
}

