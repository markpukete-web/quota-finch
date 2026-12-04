import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders

final class ReaderDescriptorTests: XCTestCase {
    private func descriptor(
        cost: CollectionCost = .free, poll: TimeInterval = 300, floor: TimeInterval = 30
    ) throws -> ReaderDescriptor {
        try ReaderDescriptor(
            provider: .claude,
            presentation: ProviderPresentation(
                displayName: "Claude", compactLabel: "CL", accessibilityName: "Claude usage",
                corePool: ClaudeUsageDecoder.subscriptionPoolID
            ),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            cost: cost, pollInterval: poll, minimumInterval: floor
        )
    }

    func testHoldsItsParts() throws {
        let d = try descriptor()
        XCTAssertEqual(d.provider, .claude)
        XCTAssertEqual(d.presentation.compactLabel, "CL")
        XCTAssertEqual(d.cost, .free)
        XCTAssertEqual(d.pollInterval, 300)
    }

    /// The UI needs a label as DATA. Without one it would switch on ProviderID,
    /// which is the coupling the spec's extensibility rule forbids.
    func testPresentationCarriesTheMenuBarLabel() throws {
        XCTAssertFalse(try descriptor().presentation.compactLabel.isEmpty)
    }

    func testRejectsNonSensicalIntervals() {
        XCTAssertThrowsError(try descriptor(poll: 0))
        XCTAssertThrowsError(try descriptor(poll: -1))
        XCTAssertThrowsError(try descriptor(poll: .nan))
        XCTAssertThrowsError(try descriptor(poll: .infinity))
        XCTAssertThrowsError(try descriptor(floor: -1))
        XCTAssertThrowsError(try descriptor(floor: .nan))
    }

    func testRejectsAFloorLongerThanThePollInterval() {
        XCTAssertThrowsError(try descriptor(poll: 30, floor: 300)) { error in
            XCTAssertEqual(error as? DescriptorError, .floorExceedsPollInterval)
        }
    }

    func testCollectionCostDistinguishesFreeFromSessionStarting() {
        XCTAssertNotEqual(CollectionCost.free, CollectionCost.startsModelSession)
    }

    func testAcceptsZeroMinimumInterval() throws {
        let d = try descriptor(poll: 300, floor: 0)
        XCTAssertEqual(d.minimumInterval, 0)
    }

    func testRetainsLastGoodOnFailureDefaultsToTrue() throws {
        let d = try descriptor()
        XCTAssertTrue(d.retainsLastGoodOnFailure)
    }

    func testRetainsLastGoodOnFailureCanBeExplicitlyConfigured() throws {
        let d = try ReaderDescriptor(
            provider: .antigravity,
            presentation: ProviderPresentation(displayName: "AG", compactLabel: "AG", accessibilityName: "AG", corePool: try! QuotaPool(validating: "gemini")),
            source: try SourceID(validating: "ag.source"),
            sourceDisplayName: "AG Source",
            cost: .free,
            pollInterval: 60,
            minimumInterval: 5,
            retainsLastGoodOnFailure: false
        )
        XCTAssertFalse(d.retainsLastGoodOnFailure)
    }

    func testProductionReadersDeclareTheirCorePools() {
        XCTAssertEqual(ClaudeUsageReader.defaultDescriptor.presentation.corePool?.rawValue, "claude.subscription")
        XCTAssertEqual(ClaudeDesktopUsageReader.defaultDescriptor.presentation.corePool?.rawValue, "claude.subscription")
        XCTAssertEqual(CodexUsageReader.defaultDescriptor.presentation.corePool?.rawValue, "codex.subscription")
        XCTAssertEqual(AntigravityUsageReader.defaultDescriptor.presentation.corePool?.rawValue, "gemini")
    }

    func testKnownProvidersListEachProviderOnceWithItsProductionPool() {
        let descriptors = KnownProviders.descriptors
        XCTAssertEqual(descriptors.count, 3)
        let ids = descriptors.map(\.provider)
        XCTAssertEqual(Set(ids).count, 3, "IDs must be unique")

        let claudeExpected = ClaudeUsageReader.defaultDescriptor
        let codexExpected = CodexUsageReader.defaultDescriptor
        let agExpected = AntigravityUsageReader.defaultDescriptor

        let claudeKnown = KnownProviders.descriptor(for: .claude)
        XCTAssertEqual(claudeKnown?.presentation.corePool, claudeExpected.presentation.corePool)
        XCTAssertEqual(claudeKnown?.presentation.corePool?.rawValue, "claude.subscription")
        XCTAssertEqual(claudeKnown?.presentation.displayName, claudeExpected.presentation.displayName)
        XCTAssertEqual(claudeKnown?.pollInterval, claudeExpected.pollInterval)

        let codexKnown = KnownProviders.descriptor(for: .codex)
        XCTAssertEqual(codexKnown?.presentation.corePool, codexExpected.presentation.corePool)
        XCTAssertEqual(codexKnown?.presentation.corePool?.rawValue, "codex.subscription")
        XCTAssertEqual(codexKnown?.presentation.displayName, codexExpected.presentation.displayName)
        XCTAssertEqual(codexKnown?.pollInterval, codexExpected.pollInterval)

        let agKnown = KnownProviders.descriptor(for: .antigravity)
        XCTAssertEqual(agKnown?.presentation.corePool, agExpected.presentation.corePool)
        XCTAssertEqual(agKnown?.presentation.corePool?.rawValue, "gemini")
        XCTAssertEqual(agKnown?.presentation.displayName, agExpected.presentation.displayName)
        XCTAssertEqual(agKnown?.pollInterval, agExpected.pollInterval)

        XCTAssertEqual(
            ClaudeDesktopUsageReader.defaultDescriptor.presentation.corePool,
            ClaudeUsageReader.defaultDescriptor.presentation.corePool
        )
    }
}
