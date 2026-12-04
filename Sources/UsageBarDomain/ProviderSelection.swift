import Foundation

/// Which providers Mark has switched off, and the order he dragged them into.
///
/// Polarity: this type stores **off**, because the coordinator refuses reads of an off provider
/// and "not in the off set" is the safe default for a provider added after the setting was saved.
/// The UI speaks **on**, so `setting(_:on:)` takes the checkbox's meaning.
///
/// Both fields hold registered providers only. A stored id from a removed or renamed provider is
/// dropped when the setting is read, so it can never reach the coordinator (v1.3 design, 4 Nov 2026).
public struct ProviderSelection: Equatable, Sendable {
    /// Every registered provider exactly once, on or off. Settings and History draw this order.
    public let order: [ProviderID]
    /// Registered providers that must not be read.
    public let off: Set<ProviderID>

    /// `order` without the off providers. The popover draws this order.
    public var active: [ProviderID] { order.filter { !off.contains($0) } }

    private init(order: [ProviderID], off: Set<ProviderID>) {
        self.order = order
        self.off = off
    }

    /// Builds a selection from whatever was stored, which may be absent, stale or hand-edited.
    /// `registered` is also the default order: stored ids come first in their stored order, then every
    /// registered id the stored order lacks, in `registered` order. A provider absent from `storedOff` is on.
    public static func normalized(storedOrder: [String]?, storedOff: [String]?, registered: [ProviderID]) -> ProviderSelection {
        let byRaw = Dictionary(registered.map { ($0.rawValue, $0) }, uniquingKeysWith: { first, _ in first })
        var order: [ProviderID] = []
        var seen: Set<ProviderID> = []
        for id in (storedOrder ?? []).compactMap({ byRaw[$0] }) + registered where seen.insert(id).inserted {
            order.append(id)
        }
        return ProviderSelection(order: order, off: Set((storedOff ?? []).compactMap { byRaw[$0] }))
    }

    /// `on` is the checkbox's meaning: `false` adds the provider to the off set. Its place in `order` never
    /// changes. An unregistered provider changes nothing.
    public func setting(_ provider: ProviderID, on: Bool) -> ProviderSelection {
        guard order.contains(provider) else { return self }
        var off = off
        if on { off.remove(provider) } else { off.insert(provider) }
        return ProviderSelection(order: order, off: off)
    }

    /// Same meaning as SwiftUI's `Array.move(fromOffsets:toOffset:)`, which `onMove` hands us: `toOffset`
    /// is the gap in `order` before the moved rows are taken out. Written out here because the domain
    /// module does not import SwiftUI.
    public func moving(fromOffsets source: IndexSet, toOffset destination: Int) -> ProviderSelection {
        let valid = source.filteredIndexSet { order.indices.contains($0) }
        let moved = valid.map { order[$0] }
        var remaining = order.enumerated().filter { !valid.contains($0.offset) }.map(\.element)
        let insertAt = min(max(destination - valid.count(in: 0..<max(destination, 0)), 0), remaining.count)
        remaining.insert(contentsOf: moved, at: insertAt)
        return ProviderSelection(order: remaining, off: off)
    }
}
