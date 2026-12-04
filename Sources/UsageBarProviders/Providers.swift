import Foundation

/// Provider adapters. May depend on UsageBarDomain and on capability protocols
/// only. Never on UsageBarRuntime — the manifest enforces it, PackageStructureTests
/// guards it.
public enum UsageBarProviders {}

public func sanitizeDisplayString(_ input: String) -> String {
    let filteredScalars = input.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
    let filteredString = String(String.UnicodeScalarView(filteredScalars))
    let trimmed = filteredString.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.count > 80 {
        return String(trimmed.prefix(79)) + "\u{2026}"
    }
    return trimmed
}
