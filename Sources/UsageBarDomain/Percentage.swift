public enum PercentageError: Error, Equatable, Sendable {
    case notFinite
    case outOfRange(Double)
    case fractionOutOfRange(Double)
}

/// A used-quota percentage, 0...100, that cannot hold a nonsense value.
///
/// Every adapter normalises through this type. Three orientations are in
/// circulation — Claude returns used percent, CodexBar exposes percent left, and
/// Antigravity's wire format is a remaining fraction in 0...1 — so the arithmetic
/// lives in exactly one place with tests at both ends and the middle.
public struct Percentage: Hashable, Sendable, Codable {
    public let used: Double

    public init(used value: Double) throws {
        guard value.isFinite else { throw PercentageError.notFinite }
        guard (0.0...100.0).contains(value) else { throw PercentageError.outOfRange(value) }
        // -0.0 compares equal to 0 but prints and encodes as "-0". Normalise it
        // so it can never reach a gauge or a cache file.
        self.used = value == 0 ? 0 : value
    }

    /// No use. It is a constant, so no caller needs `try` for it.
    public static let zero = Percentage()

    private init() {
        self.used = 0
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(Double.self)
        try self.init(used: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(used)
    }
}

/// The orientation choice stays with the adapter that knows the wire format;
/// only the arithmetic is shared. A domain type must not infer from a field name
/// whether a stored number means used or remaining.
public enum PercentageConversion {
    public static func usedFromRemainingFraction(_ value: Double) throws -> Percentage {
        guard value.isFinite else { throw PercentageError.notFinite }
        guard (0.0...1.0).contains(value) else { throw PercentageError.fractionOutOfRange(value) }
        return try Percentage(used: (1 - value) * 100)
    }
}
