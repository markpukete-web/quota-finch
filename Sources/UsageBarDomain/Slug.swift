public enum SlugError: Error, Equatable, Sendable {
    case empty
    case tooLong(Int)
    /// "", ".", ".x", "x.", "x..y" — a dot with nothing beside it.
    case emptyComponent
    case illegalCharacter(Character)
    case componentStartsIllegally(Character)
}

/// The one validation routine for every identifier in the system.
///
/// An identifier is dot-separated components, each `[a-z0-9][a-z0-9_-]*`. A
/// character whitelist alone is NOT enough: it accepts ".", ".claude", "claude."
/// and "-", and these strings become path components — the current directory, a
/// hidden file, a trailing-dot file and a leading dash. Verified against the
/// compiled implementation before this plan was written.
enum Slug {
    static let maximumLength = 64
    static let componentCharacters = Set("abcdefghijklmnopqrstuvwxyz0123456789_-")
    static let componentStart = Set("abcdefghijklmnopqrstuvwxyz0123456789")

    static func validate(_ raw: String) throws -> String {
        guard !raw.isEmpty else { throw SlugError.empty }
        guard raw.count <= maximumLength else { throw SlugError.tooLong(raw.count) }
        for component in raw.split(separator: ".", omittingEmptySubsequences: false) {
            guard let first = component.first else { throw SlugError.emptyComponent }
            guard componentStart.contains(first) else {
                throw SlugError.componentStartsIllegally(first)
            }
            if let bad = component.first(where: { !componentCharacters.contains($0) }) {
                throw SlugError.illegalCharacter(bad)
            }
        }
        return raw
    }
}
