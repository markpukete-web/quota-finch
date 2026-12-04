/// A string that resists reaching a log by accident.
///
/// Deliberately **not** `Codable`, `Equatable` or `Hashable`: it must never be
/// persisted, and comparing two secrets is what `CredentialFingerprint` is for.
/// `reveal()` is named so a reviewer can grep every place a secret is unwrapped.
///
/// **This prevents accidental interpolation and encoding. It does not make
/// disclosure impossible.** `dump` reflects over stored properties and prints the
/// value regardless; there is a test asserting exactly that, so the limit stays
/// visible rather than becoming folklore. Nothing here may call `dump` on one.
public struct SecretString: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private let value: String

    public init(_ value: String) { self.value = value }

    public func reveal() -> String { value }

    public var description: String { "<redacted>" }
    public var debugDescription: String { "<redacted>" }
}
