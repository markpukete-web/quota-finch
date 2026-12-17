import Foundation

/// Session or weekly. The exact moment always comes from the source's own reset
/// field, never from arithmetic here, so the difference between Claude's rolling
/// seven days and Antigravity's scheduled week does not need modelling.
public enum QuotaPeriod: String, Hashable, Sendable, Codable {
    case session
    case weekly
}

/// A pool's display name, carried alongside the windows rather than inside the
/// identity. Stored as an array on the snapshot, not a dictionary: dictionary
/// coding with a non-String key produces a surprising durable form.
public struct QuotaPoolInfo: Hashable, Sendable, Codable {
    public let pool: QuotaPool
    public let displayName: String

    public init(pool: QuotaPool, displayName: String) {
        self.pool = pool
        self.displayName = displayName
    }
}

public enum WindowSemantics: String, Hashable, Sendable, Codable {
    case fixedBoundary
    case idleRolling
    case unknown
}

/// One quota window. Exact reset times are a product requirement: a source that
/// cannot supply one invalidates the read rather than publishing a window with an
/// invented or zeroed reset.
///
/// One exception, and only one. A window nobody has used yet has not started, so it
/// has no reset. Since 24 Nov 2026 Antigravity leaves `resetTime` out of a bucket at
/// `remainingFraction` 1 (capture: `Tests/Fixtures/antigravity-quota-summary-untouched-3p.json`).
/// Mark chose on 25 Nov 2026 to show such a window rather than blank the card. It is
/// built only by `untouched(id:pool:period:displayLabel:)`, or decoded from a stored
/// form that proves it is one, so `resetsAt == nil` always means 0% used and
/// `.idleRolling`. A fixed-boundary window with no reset cannot be built or decoded.
/// Plan: `docs/superpowers/plans/2026-11-25-antigravity-untouched-window.md`.
public struct UsageWindow: Hashable, Sendable, Codable {
    public let id: WindowID
    public let pool: QuotaPool
    public let period: QuotaPeriod
    /// Presentation only — "5h", "7d", "Weekly". Never an identity.
    public let displayLabel: String
    public let used: Percentage
    /// nil only for an untouched window. See the type's comment.
    public let resetsAt: Date?
    public let semantics: WindowSemantics
    /// The window's whole length in seconds, as its provider defines it: Codex sends it, Claude and Antigravity name
    /// it. The popover's pace tick needs it to place the reset on the bar. nil means unknown: a window stored before
    /// 14 Dec 2026, or one built without it. A nil length draws no tick, and nothing else reads it. Not checked here,
    /// so `CoordinatorStatusItem.paceTimeLeftFraction` guards it (plan `2026-12-14-pace-tick-and-codex-untouched.md`).
    public let length: TimeInterval?

    public init(
        id: WindowID,
        pool: QuotaPool,
        period: QuotaPeriod,
        displayLabel: String,
        used: Percentage,
        resetsAt: Date,
        semantics: WindowSemantics = .fixedBoundary,
        length: TimeInterval? = nil
    ) {
        self.id = id
        self.pool = pool
        self.period = period
        self.displayLabel = displayLabel
        self.used = used
        self.resetsAt = resetsAt
        self.semantics = semantics
        self.length = length
    }

    /// A window the source reports at 0% with no boundary: nobody has used it, so it has not started. This is
    /// not a dated `.idleRolling` window, which still carries the boundary the source reported.
    public static func untouched(
        id: WindowID,
        pool: QuotaPool,
        period: QuotaPeriod,
        displayLabel: String,
        length: TimeInterval? = nil
    ) -> UsageWindow {
        UsageWindow(untouchedID: id, pool: pool, period: period, displayLabel: displayLabel, length: length)
    }

    /// The three values that make a window untouched are set here, not passed in, so no caller can vary them.
    private init(untouchedID id: WindowID, pool: QuotaPool, period: QuotaPeriod, displayLabel: String, length: TimeInterval?) {
        self.id = id
        self.pool = pool
        self.period = period
        self.displayLabel = displayLabel
        self.used = .zero
        self.resetsAt = nil
        self.semantics = .idleRolling
        self.length = length
    }

    enum CodingKeys: String, CodingKey {
        case id, pool, period, displayLabel, used, resetsAt, semantics, length
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(WindowID.self, forKey: .id)
        self.pool = try container.decode(QuotaPool.self, forKey: .pool)
        self.period = try container.decode(QuotaPeriod.self, forKey: .period)
        self.displayLabel = try container.decode(String.self, forKey: .displayLabel)
        self.used = try container.decode(Percentage.self, forKey: .used)
        let storedSemantics = try container.decodeIfPresent(WindowSemantics.self, forKey: .semantics)
        // Read before the untouched return below, so both paths share the check.
        self.length = try Self.decodeLength(from: container, id: id)
        guard container.contains(.resetsAt) else {
            // No reset is stored only for an untouched window, so the stored form must prove it is one. Each way it
            // can fail has its own message, so a corrupt file says which part was wrong.
            guard let storedSemantics else {
                let detail = container.contains(.semantics) ? "null semantics" : "no semantics"
                throw Self.corrupt("Window \(id.rawValue) has no resetsAt and \(detail)", in: container)
            }
            guard storedSemantics == .idleRolling else {
                throw Self.corrupt("Window \(id.rawValue) has no resetsAt with semantics \(storedSemantics.rawValue)", in: container)
            }
            guard used == .zero else {
                throw Self.corrupt("Window \(id.rawValue) has no resetsAt with used \(used.used)", in: container)
            }
            self.resetsAt = nil
            self.semantics = storedSemantics
            return
        }
        // The writer leaves the key out for an untouched window and never writes null. A null is not that window.
        if try container.decodeNil(forKey: .resetsAt) {
            throw Self.corrupt("Window \(id.rawValue) resetsAt is null", in: container)
        }
        self.resetsAt = try container.decode(Date.self, forKey: .resetsAt)
        self.semantics = storedSemantics ?? .unknown
    }

    /// The writer leaves the key out when the length is unknown, and a provider's length is never 0 or less, so a
    /// null, zero or negative stored length is not a window this app wrote. No `isFinite` check: JSON cannot carry a
    /// non-finite number, and `JSONDecoder` refuses `1e400` itself (Lead's run, 14 Dec 2026).
    private static func decodeLength(from container: KeyedDecodingContainer<CodingKeys>, id: WindowID) throws -> TimeInterval? {
        guard container.contains(.length) else { return nil }
        if try container.decodeNil(forKey: .length) {
            throw corrupt("Window \(id.rawValue) length is null", in: container, key: .length)
        }
        let length = try container.decode(TimeInterval.self, forKey: .length)
        guard length > 0 else {
            throw corrupt("Window \(id.rawValue) length is \(length)", in: container, key: .length)
        }
        return length
    }

    private static func corrupt(
        _ description: String,
        in container: KeyedDecodingContainer<CodingKeys>,
        key: CodingKeys = .resetsAt
    ) -> DecodingError {
        DecodingError.dataCorrupted(DecodingError.Context(codingPath: container.codingPath + [key], debugDescription: description))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(pool, forKey: .pool)
        try container.encode(period, forKey: .period)
        try container.encode(displayLabel, forKey: .displayLabel)
        try container.encode(used, forKey: .used)
        try container.encodeIfPresent(resetsAt, forKey: .resetsAt)
        try container.encode(semantics, forKey: .semantics)
        try container.encodeIfPresent(length, forKey: .length)
    }

    /// Composite presentation identity combining pool, period, and window ID
    /// to ensure row identity uniqueness in SwiftUI ForEach loops.
    public var compositeIdentity: String {
        "\(pool.rawValue)/\(period.rawValue)/\(id.rawValue)"
    }
}

