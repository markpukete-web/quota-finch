import Foundation

public enum DescriptorError: Error, Equatable, Sendable {
    case invalidPollInterval(TimeInterval)
    case invalidMinimumInterval(TimeInterval)
    case floorExceedsPollInterval
}

/// Whether reading a provider starts a billable model session.
///
/// **Disclosure, not enforcement.** A reader can declare `.free` and do anything
/// its capabilities permit; the real boundary is what the composition root hands
/// it, plus the module split and the forbidden-operation scan. The coordinator
/// still refuses anything but `.free`, as one layer of several.
public enum CollectionCost: Sendable, Equatable {
    case free
    case startsModelSession
}

/// Everything the UI needs to name a provider, carried as data so no core code
/// branches on provider identity.
public struct ProviderPresentation: Sendable, Equatable {
    public let displayName: String
    public let compactLabel: String
    public let accessibilityName: String
    /// The pool whose windows lead this provider's row in Quota and draw as its lines in History.
    /// `nil` is an explicit declaration that no pool leads: Quota shows every pool expanded, as for an
    /// unmapped provider today, and History draws every window.
    public let corePool: QuotaPool?
    public let showsInactiveSessionWhenAbsent: Bool

    public init(
        displayName: String,
        compactLabel: String,
        accessibilityName: String,
        corePool: QuotaPool?,
        showsInactiveSessionWhenAbsent: Bool = true
    ) {
        self.displayName = displayName
        self.compactLabel = compactLabel
        self.accessibilityName = accessibilityName
        self.corePool = corePool
        self.showsInactiveSessionWhenAbsent = showsInactiveSessionWhenAbsent
    }
}

public struct ReaderDescriptor: Sendable, Equatable {
    public let provider: ProviderID
    public let presentation: ProviderPresentation
    public let source: SourceID
    public let sourceDisplayName: String
    public let cost: CollectionCost
    public let pollInterval: TimeInterval
    public let minimumInterval: TimeInterval
    public let retainsLastGoodOnFailure: Bool

    public init(
        provider: ProviderID,
        presentation: ProviderPresentation,
        source: SourceID,
        sourceDisplayName: String,
        cost: CollectionCost,
        pollInterval: TimeInterval,
        minimumInterval: TimeInterval,
        retainsLastGoodOnFailure: Bool = true
    ) throws {
        guard pollInterval.isFinite, pollInterval > 0 else {
            throw DescriptorError.invalidPollInterval(pollInterval)
        }
        guard minimumInterval.isFinite, minimumInterval >= 0 else {
            throw DescriptorError.invalidMinimumInterval(minimumInterval)
        }
        guard minimumInterval <= pollInterval else { throw DescriptorError.floorExceedsPollInterval }
        self.provider = provider
        self.presentation = presentation
        self.source = source
        self.sourceDisplayName = sourceDisplayName
        self.cost = cost
        self.pollInterval = pollInterval
        self.minimumInterval = minimumInterval
        self.retainsLastGoodOnFailure = retainsLastGoodOnFailure
    }
}

/// One provider's read. `async` so cancellation, timeout and sleep/wake are
/// describable. Returns only what the reader observed; the coordinator stamps
/// provider, source and time from the registered descriptor and its clock.
public protocol UsageReader: Sendable {
    var descriptor: ReaderDescriptor { get }
    func read(intent: Intent) async throws -> ProviderReading
}

extension UsageReader {
    public func read() async throws -> ProviderReading {
        try await read(intent: .scheduled)
    }
}

/// A single source capability for Antigravity, backing the composite reader.
public protocol AntigravitySource: Sendable {
    var sourceID: SourceID { get }
    var sourceDisplayName: String { get }
    func read(intent: Intent) async throws -> ProviderReading
    func read(intent: Intent, startedAt: ContinuousClock.Instant) async throws -> ProviderReading
}

extension AntigravitySource {
    public func read() async throws -> ProviderReading {
        try await read(intent: .scheduled)
    }

    public func read(intent: Intent, startedAt: ContinuousClock.Instant) async throws -> ProviderReading {
        try await read(intent: intent)
    }
}

