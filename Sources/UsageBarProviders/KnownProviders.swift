import Foundation
import UsageBarDomain

/// Every provider whose retained history this build can chart, whether or not it is registered now.
/// Registration says what is configured; this says which of a provider's pools lead, so a provider that has
/// been switched off or replaced still draws its core lines and never its side pools (Mark's point 5; Codex
/// plan review F4, 28 Sep 2026). One entry per provider. When a reader is removed from the build, keep its
/// entry here, written out, so its retained history still charts.
public enum KnownProviders {
    public static let descriptors: [ReaderDescriptor] = [
        ClaudeUsageReader.defaultDescriptor,
        CodexUsageReader.defaultDescriptor,
        AntigravityUsageReader.defaultDescriptor,
    ]

    public static func descriptor(for provider: ProviderID) -> ReaderDescriptor? {
        descriptors.first { $0.provider == provider }
    }
}
