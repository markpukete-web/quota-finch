import Foundation

/// Why a source could not be read right now, in the terms the UI needs. These
/// stay distinct all the way to the card: a closed app, a missing credential and
/// a refused connection have different remedies, and collapsing them tells the
/// user something specific that is untrue.
public enum ReadFailure: Error, Hashable, Sendable {
    /// The source is not there to be read — not an error condition.
    case unavailable(Unavailability)
    case authenticationRequired(remedy: String)
    /// Absolute deadline, not a duration, so it survives a restart without drift.
    case rateLimited(until: Date)
    case transport(String)
    case invalidPayload(String)
    /// A shape we do not understand — version drift, or a lower-fidelity source.
    case unsupportedPayload(String)
}

public enum Unavailability: Hashable, Sendable {
    /// Antigravity is closed. Availability, not a network error.
    case providerNotRunning
    case credentialMissing
    case endpointNotFound
    case authorizationNeededNotAsked
    case providerBinaryMissing
    case providerSpawnFailed(String)
    case providerNotReady
    /// Keychain access was denied (e.g. ACL refusal, system policy, or user refusal).
    /// Kept out of `.transport` so an access denial is not given exponential backoff,
    /// and so the popover keeps the Refresh button that can retry it. Does not assert
    /// that a human prompt was shown or that a user explicitly clicked Deny.
    case authorizationDeclined
    /// The item was not returned, and we cannot say why. `/usr/bin/security` collapses a genuine
    /// absence and a keychain search failure into the same exit 44: Apple's
    /// `find_first_generic_password` returns NULL on either and the caller converts it to
    /// `errSecItemNotFound`, so the distinction is destroyed before it reaches us. Kept separate
    /// from `credentialMissing`, which the in-process and Codex sources use where absence really is
    /// established — reporting this one as "credential missing" would turn our uncertainty into a
    /// confident diagnosis and send the user to fix the wrong thing. Sam's ruling, 2026-09-05.
    case credentialUnreadable
}

extension Unavailability {
    public static let interactionNotAllowed = Unavailability.authorizationNeededNotAsked
}

extension ReadFailure {
    public static let authorizationNeededNotAsked = ReadFailure.unavailable(.authorizationNeededNotAsked)
    public static let interactionNotAllowed = ReadFailure.unavailable(.authorizationNeededNotAsked)
}

extension ReadFailure: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unavailable(let unavail):
            switch unavail {
            case .authorizationNeededNotAsked:
                return "Authorisation needed, not asked"
            case .credentialUnreadable:
                return "Credentials unreadable"
            case .providerSpawnFailed(let detail):
                return "Unavailable: providerSpawnFailed (\(detail))"
            default:
                return "Unavailable: \(unavail)"
            }
        case .authenticationRequired(let remedy):
            return "Authentication required: \(remedy)"
        case .rateLimited(let until):
            return "Rate limited until \(until)"
        case .transport(let msg):
            return "Transport failure: \(msg)"
        case .invalidPayload(let msg):
            return "Invalid payload: \(msg)"
        case .unsupportedPayload(let msg):
            return "Unsupported payload: \(msg)"
        }
    }
}

