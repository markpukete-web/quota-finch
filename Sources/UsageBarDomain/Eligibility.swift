import Foundation

public enum Eligibility {
    /// How long a reading counts. The menu bar icon times its next change from this, so the card and the icon
    /// stop counting a reading at the same moment (icon attention plan, 12 Dec 2026).
    public static let maxStaleness: TimeInterval = 1800

    public static func isSnapshotCurrent(
        readAt: Date,
        now: Date,
        maxStaleness: TimeInterval = Eligibility.maxStaleness
    ) -> Bool {
        guard readAt <= now else { return false }
        guard now.timeIntervalSince(readAt) < maxStaleness else { return false }
        return true
    }

    public static func isEligible(
        window: UsageWindow,
        snapshotReadAt: Date,
        now: Date,
        maxStaleness: TimeInterval = Eligibility.maxStaleness
    ) -> Bool {
        guard isSnapshotCurrent(readAt: snapshotReadAt, now: now, maxStaleness: maxStaleness) else { return false }
        // An untouched window has no reset to pass, so only staleness withdraws it.
        if let resetsAt = window.resetsAt, resetsAt <= now { return false }
        return true
    }
}

public struct MenuBarSlot: Equatable, Sendable {
    public let provider: ProviderID
    public let presentation: ProviderPresentation
    public let value: Percentage?
    public let isRefreshing: Bool
    public let status: ProviderStatus

    public init(
        provider: ProviderID,
        presentation: ProviderPresentation,
        value: Percentage?,
        isRefreshing: Bool,
        status: ProviderStatus
    ) {
        self.provider = provider
        self.presentation = presentation
        self.value = value
        self.isRefreshing = isRefreshing
        self.status = status
    }
}

public struct MenuBarHeadline: Equatable, Sendable {
    public let provider: ProviderID
    public let compactLabel: String
    public let value: Percentage
    /// nil for an untouched window, which has not started.
    public let resetsAt: Date?
    public let isRefreshing: Bool

    public init(
        provider: ProviderID,
        compactLabel: String,
        value: Percentage,
        resetsAt: Date?,
        isRefreshing: Bool
    ) {
        self.provider = provider
        self.compactLabel = compactLabel
        self.value = value
        self.resetsAt = resetsAt
        self.isRefreshing = isRefreshing
    }
}

public enum MenuBarModel {
    public static func slots(
        states: [ProviderID: ProviderState],
        registry: ProviderRegistry,
        now: Date
    ) -> [MenuBarSlot] {
        registry.pinned.compactMap { provider -> MenuBarSlot? in
            guard let desc = registry.descriptors[provider] else { return nil }
            let state = states[provider] ?? ProviderState()

            var highestUsed: Percentage? = nil
            if let snapshot = state.lastGood {
                let eligible = snapshot.windows.filter {
                    Eligibility.isEligible(window: $0, snapshotReadAt: snapshot.readAt, now: now)
                }
                highestUsed = eligible.map(\.used).max(by: { $0.used < $1.used })
            }

            return MenuBarSlot(
                provider: provider,
                presentation: desc.presentation,
                value: highestUsed,
                isRefreshing: state.isRefreshing,
                status: state.status
            )
        }
    }

    public static func headline(
        states: [ProviderID: ProviderState],
        registry: ProviderRegistry,
        now: Date
    ) -> MenuBarHeadline? {
        struct Candidate {
            let provider: ProviderID
            let compactLabel: String
            let window: UsageWindow
            let isRefreshing: Bool
            let pinIndex: Int
        }

        var candidates: [Candidate] = []

        for (index, provider) in registry.pinned.enumerated() {
            guard let desc = registry.descriptors[provider] else { continue }
            let state = states[provider] ?? ProviderState()
            guard let snapshot = state.lastGood else { continue }

            let eligible = snapshot.windows.filter {
                Eligibility.isEligible(window: $0, snapshotReadAt: snapshot.readAt, now: now)
            }

            for win in eligible {
                candidates.append(Candidate(
                    provider: provider,
                    compactLabel: desc.presentation.compactLabel,
                    window: win,
                    isRefreshing: state.isRefreshing,
                    pinIndex: index
                ))
            }
        }

        guard let best = candidates.max(by: { a, b in
            if a.window.used.used != b.window.used.used {
                return a.window.used.used < b.window.used.used
            }
            return a.pinIndex > b.pinIndex
        }) else {
            return nil
        }

        return MenuBarHeadline(
            provider: best.provider,
            compactLabel: best.compactLabel,
            value: best.window.used,
            resetsAt: best.window.resetsAt,
            isRefreshing: best.isRefreshing
        )
    }
}
