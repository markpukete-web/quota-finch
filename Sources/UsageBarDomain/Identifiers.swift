/// A validated, string-backed identifier. `Tag` is phantom: never stored, and it
/// stops a `WindowID` being passed where a `ProviderID` belongs.
///
/// Open rather than an enum, so adding a provider edits no core type — but
/// validated, because these become filenames and dictionary keys, and pool and
/// window ids are derived from provider payloads.
public struct Identifier<Tag: Sendable>: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String

    public init(validating raw: String) throws {
        self.rawValue = try Slug.validate(raw)
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self.rawValue = try Slug.validate(raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

private extension Identifier {
    /// Compile-time-known literals only. There is deliberately no `unchecked`
    /// initialiser: that would be a permanent back door around "every identifier
    /// is validated at construction", and a typo in a constant would compile.
    /// A malformed literal here is a source defect, so it traps loudly.
    static func literal(_ raw: String) -> Identifier {
        do { return try Identifier(validating: raw) }
        catch { preconditionFailure("malformed identifier literal in source: \(raw) — \(error)") }
    }
}

public enum ProviderTag: Sendable {}
public enum QuotaPoolTag: Sendable {}
public enum WindowTag: Sendable {}
public enum SourceTag: Sendable {}

public typealias ProviderID = Identifier<ProviderTag>
public typealias QuotaPool  = Identifier<QuotaPoolTag>
public typealias WindowID   = Identifier<WindowTag>
public typealias SourceID   = Identifier<SourceTag>

public extension Identifier where Tag == ProviderTag {
    static let claude      = ProviderID.literal("claude")
    static let codex       = ProviderID.literal("codex")
    static let antigravity = ProviderID.literal("antigravity")
}
