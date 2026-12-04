import Foundation

public enum CoordinatorConfigurationError: Error, Equatable, Sendable {
    case nonFreeCollectionCost(ProviderID)
    case duplicateProvider(ProviderID)
    case pinnedProviderNotRegistered(ProviderID)
    case duplicatePinnedProvider(ProviderID)
    case invalidTimeout(Duration)
}

public struct ProviderRegistry: Sendable {
    public let readers: [ProviderID: any UsageReader]
    public let descriptors: [ProviderID: ReaderDescriptor]
    public let pinned: [ProviderID]

    public init(readers: [any UsageReader], pinned: [ProviderID]) throws {
        var readerMap: [ProviderID: any UsageReader] = [:]
        var descriptorMap: [ProviderID: ReaderDescriptor] = [:]

        for reader in readers {
            let desc = reader.descriptor
            guard desc.cost == .free else {
                throw CoordinatorConfigurationError.nonFreeCollectionCost(desc.provider)
            }
            if readerMap[desc.provider] != nil {
                throw CoordinatorConfigurationError.duplicateProvider(desc.provider)
            }
            readerMap[desc.provider] = reader
            descriptorMap[desc.provider] = desc
        }

        var seenPinned: Set<ProviderID> = []
        for p in pinned {
            guard readerMap[p] != nil else {
                throw CoordinatorConfigurationError.pinnedProviderNotRegistered(p)
            }
            if seenPinned.contains(p) {
                throw CoordinatorConfigurationError.duplicatePinnedProvider(p)
            }
            seenPinned.insert(p)
        }

        self.readers = readerMap
        self.descriptors = descriptorMap
        self.pinned = pinned
    }
}
