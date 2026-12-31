import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

/// A limit Antigravity names but marks `disabled`: words, and never a number. Plan:
/// `docs/superpowers/plans/2027-01-01-antigravity-disabled-bucket.md`, tests D1 to D8. D5, the forced reads, is in
/// `AntigravityForceRefreshTests`. Every payload is made up: no reply with a disabled bucket has been captured.
final class WithheldWindowTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let gemini = try! QuotaPool(validating: "gemini")
    private let threeP = try! QuotaPool(validating: "3p")
    private let gemini5h = try! WindowID(validating: "antigravity.gemini-5h")
    private let geminiWeekly = try! WindowID(validating: "antigravity.gemini-weekly")

    private static let base: Set<String> = ["gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"]

    // MARK: - Fixtures

    /// Gemini 5h is 40% used and its week 30%. The "Claude and GPT models" limits are 20% and 10%. `edits` changes a bucket's
    /// keys, and an `NSNull` stays a JSON null.
    private func payload(
        ids: Set<String> = base,
        weeklyFirst: Bool = false,
        editing edits: [String: [String: Any]] = [:]
    ) throws -> Data {
        let iso = ISO8601DateFormatter()
        func bucket(_ id: String, _ window: String, _ remaining: Double, resetsIn: TimeInterval) -> [String: Any]? {
            guard ids.contains(id) else { return nil }
            let bucket: [String: Any] = [
                "bucketId": id, "displayName": "Limit", "window": window, "remainingFraction": remaining,
                "resetTime": iso.string(from: now.addingTimeInterval(resetsIn)),
            ]
            return bucket.merging(edits[id] ?? [:]) { _, new in new }
        }
        func group(_ name: String, _ buckets: [[String: Any]?]) -> [String: Any]? {
            var kept = buckets.compactMap { $0 }
            if weeklyFirst { kept.reverse() }
            return kept.isEmpty ? nil : ["displayName": name, "buckets": kept]
        }
        let groups = [
            group("Gemini Models", [bucket("gemini-5h", "5h", 0.6, resetsIn: 7200),
                                    bucket("gemini-weekly", "weekly", 0.7, resetsIn: 5 * 86_400)]),
            group("Claude and GPT models", [bucket("3p-5h", "5h", 0.8, resetsIn: 3600),
                                            bucket("3p-weekly", "weekly", 0.9, resetsIn: 2 * 86_400)]),
            group("Gemini 4 Argon", [bucket("gemini-argon-wtu-weekly", "weekly", 0.5, resetsIn: 6 * 86_400)]),
        ].compactMap { $0 }
        return try JSONSerialization.data(withJSONObject: ["response": ["groups": groups]])
    }

    private func decode(
        ids: Set<String> = base,
        weeklyFirst: Bool = false,
        editing edits: [String: [String: Any]] = [:]
    ) throws -> ProviderReading {
        try AntigravityQuotaDecoder.decode(payload(ids: ids, weeklyFirst: weeklyFirst, editing: edits))
    }

    /// "antigravity." removed, and each reason beside its id.
    private func withheld(_ reading: ProviderReading) -> [String: WithheldWindow.Reason] {
        Dictionary(uniqueKeysWithValues: (reading.withheld ?? []).map {
            (String($0.id.rawValue.dropFirst("antigravity.".count)), $0.reason)
        })
    }

    private func ids(_ windows: [UsageWindow]) -> [String] {
        windows.map { String($0.id.rawValue.dropFirst("antigravity.".count)) }.sorted()
    }

    private func snapshot(
        _ reading: ProviderReading,
        provider: ProviderID = .antigravity,
        readAt: Date? = nil
    ) throws -> ProviderSnapshot {
        ProviderSnapshot(
            provider: provider, reading: reading, source: try SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity Language Server", readAt: readAt ?? now.addingTimeInterval(-60)
        )
    }

    private static let blocked: [String: [String: Any]] = [
        "gemini-5h": ["disabled": true], "gemini-weekly": ["remainingFraction": 0],
    ]

    /// The same, with the week's reset 10 seconds before `now`. A snapshot read at the default time was read before it.
    private func blockedPastTheWeeklyReset(_ pool: String) -> [String: [String: Any]] {
        [
            "\(pool)-5h": ["disabled": true],
            "\(pool)-weekly": [
                "remainingFraction": 0,
                "resetTime": ISO8601DateFormatter().string(from: now.addingTimeInterval(-10)),
            ],
        ]
    }

    // MARK: - D1 and D2. The reason

    func testDisabled5hBesideAUsedUpWeekIsBlockedByIt() throws {
        for pool in ["gemini", "3p"] {
            for weeklyFirst in [false, true] {
                for keepsReset in [true, false] {
                    var data = try JSONSerialization.jsonObject(with: payload(weeklyFirst: weeklyFirst, editing: [
                        "\(pool)-5h": ["disabled": true], "\(pool)-weekly": ["remainingFraction": 0],
                    ])) as! [String: Any]
                    if !keepsReset { data = try droppingReset(of: "\(pool)-5h", in: data) }
                    let reading = try AntigravityQuotaDecoder.decode(JSONSerialization.data(withJSONObject: data))
                    let label = "\(pool), weekly first \(weeklyFirst), reset \(keepsReset)"

                    XCTAssertEqual(withheld(reading), ["\(pool)-5h": .weeklyLimitReached], label)
                    XCTAssertEqual(ids(reading.windows), Self.base.subtracting(["\(pool)-5h"]).sorted(), label)
                    let week = try XCTUnwrap(reading.windows.first { $0.id.rawValue == "antigravity.\(pool)-weekly" })
                    XCTAssertEqual(week.used.used, 100, label)
                }
            }
        }
    }

    private func droppingReset(of id: String, in root: [String: Any]) throws -> [String: Any] {
        var response = try XCTUnwrap(root["response"] as? [String: Any])
        response["groups"] = try XCTUnwrap(response["groups"] as? [[String: Any]]).map { group -> [String: Any] in
            var group = group
            group["buckets"] = (group["buckets"] as! [[String: Any]]).map { bucket -> [String: Any] in
                bucket["bucketId"] as? String == id ? bucket.filter { $0.key != "resetTime" } : bucket
            }
            return group
        }
        return ["response": response]
    }

    func testAnyOtherDisabledLimitIsUnavailable() throws {
        let disabled: [String: Any] = ["disabled": true]
        XCTAssertEqual(withheld(try decode(editing: ["gemini-weekly": disabled])), ["gemini-weekly": .unavailable])
        XCTAssertEqual(withheld(try decode(editing: ["gemini-5h": disabled])), ["gemini-5h": .unavailable])
        XCTAssertEqual(
            withheld(try decode(editing: ["gemini-5h": disabled, "gemini-weekly": ["remainingFraction": 0.001]])),
            ["gemini-5h": .unavailable], "a week that is nearly used up is not used up")
        XCTAssertEqual(
            withheld(try decode(editing: ["gemini-5h": disabled, "gemini-weekly": ["disabled": true, "remainingFraction": 0]])),
            ["gemini-5h": .unavailable, "gemini-weekly": .unavailable], "a disabled week proves nothing")
        XCTAssertEqual(
            withheld(try decode(editing: ["gemini-5h": disabled, "3p-weekly": ["remainingFraction": 0]])),
            ["gemini-5h": .unavailable], "the other pool's week does not block this one")
    }

    func testADisabledLimitStillCountsTowardsEachAcceptedSet() throws {
        let sets: [Set<String>] = [
            Self.base, Self.base.union(["gemini-argon-wtu-weekly"]), ["gemini-weekly"], ["gemini-weekly", "3p-weekly"],
        ]
        for set in sets {
            for id in set {
                let reading = try decode(ids: set, editing: [id: ["disabled": true]])
                XCTAssertEqual(withheld(reading), [id: .unavailable])
                XCTAssertEqual(ids(reading.windows), set.subtracting([id]).sorted())
            }
        }
        let enabled = try decode(editing: ["gemini-5h": ["disabled": false]])
        XCTAssertNil(enabled.withheld, "nil when there are none, never an empty list")
        XCTAssertEqual(enabled, try decode())
    }

    /// The fraction and reset of a disabled bucket are not read, so nothing in them can fail the reading.
    func testADisabledLimitsNumberIsNotRead() throws {
        for unusable in [NSNull(), "none", -3, true] as [Any] {
            let reading = try decode(editing: [
                "gemini-5h": ["disabled": true, "remainingFraction": unusable, "resetTime": unusable],
            ])
            XCTAssertEqual(withheld(reading), ["gemini-5h": .unavailable], "\(unusable)")
        }
    }

    // MARK: - D3. Still strict

    func testDisabledMustBeABoolean() throws {
        for value in ["true", 1, 0, NSNull()] as [Any] {
            XCTAssertThrowsError(try decode(editing: ["gemini-5h": ["disabled": value]]), "\(value)") { error in
                XCTAssertEqual(error as? ReadFailure, .invalidPayload("Bucket 'gemini-5h' disabled is not a boolean"))
            }
        }
    }

    func testADisabledBucketMustStillBeIdentified() throws {
        let edits: [[String: Any]] = [["bucketId": "gemini-day"], ["window": "daily"]]
        for edit in edits {
            XCTAssertThrowsError(try decode(editing: ["gemini-5h": edit.merging(["disabled": true]) { a, _ in a }]), "\(edit)")
        }
        XCTAssertThrowsError(
            try decode(ids: ["gemini-5h", "gemini-weekly"], editing: ["gemini-5h": ["disabled": true]]),
            "a disabled bucket does not make a missing one acceptable")

        // A second, disabled copy of a bucket the reply already has. Every other check passes.
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: payload()) as? [String: Any])
        var response = try XCTUnwrap(root["response"] as? [String: Any])
        var groups = try XCTUnwrap(response["groups"] as? [[String: Any]])
        var buckets = try XCTUnwrap(groups[0]["buckets"] as? [[String: Any]])
        buckets.append(buckets[0].merging(["disabled": true]) { _, new in new })
        groups[0]["buckets"] = buckets
        response["groups"] = groups
        root["response"] = response
        let data = try JSONSerialization.data(withJSONObject: root)
        XCTAssertThrowsError(try AntigravityQuotaDecoder.decode(data)) { error in
            XCTAssertEqual(error as? ReadFailure, .invalidPayload("Duplicate bucketId 'gemini-5h' in payload"))
        }
    }

    // MARK: - D3c. The payload idle rule

    /// Gemini 5h is unused and started 100 seconds before the unused 3p 5h window, so it is chained to its old boundary.
    func testAWithheldWindowIsNotAComparatorForTheIdleRule() throws {
        let iso = ISO8601DateFormatter()
        func unused(resetsIn: TimeInterval) -> [String: Any] {
            ["remainingFraction": 1, "resetTime": iso.string(from: now.addingTimeInterval(resetsIn))]
        }
        let chained = unused(resetsIn: 17_900)
        let rolling = unused(resetsIn: 18_000)
        func semantics(_ id: String, _ reading: ProviderReading) -> WindowSemantics? {
            reading.windows.first { $0.id.rawValue == "antigravity.\(id)" }?.semantics
        }
        XCTAssertEqual(semantics("gemini-5h", try decode(editing: ["gemini-5h": chained, "3p-5h": rolling])), .fixedBoundary)
        XCTAssertEqual(
            semantics("gemini-5h", try decode(editing: [
                "gemini-5h": chained, "3p-5h": rolling.merging(["disabled": true]) { _, new in new },
            ])),
            .idleRolling, "the loss the plan accepts: the only window that showed it was chained is withheld")

        XCTAssertEqual(
            semantics("3p-weekly", try decode(editing: [
                "gemini-5h": ["disabled": true], "3p-5h": ["disabled": true], "3p-weekly": unused(resetsIn: 6 * 86_400),
            ])),
            .unknown, "with no 5h window left, nothing tells rolling from just reset")
    }

    // MARK: - D4. The stored form

    func testStoredWithheldLimitsRoundTrip() throws {
        let original = try snapshot(decode(editing: Self.blocked))
        XCTAssertEqual(original.withheld?.count, 1)
        let data = try CacheCoding.encoder().encode(original)
        XCTAssertEqual(try CacheCoding.decoder().decode(ProviderSnapshot.self, from: data), original)

        // A reading with none stores no key, which is also what every earlier version stored.
        let plain = try CacheCoding.encoder().encode(try snapshot(decode()))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: Any])
        XCTAssertFalse(object.keys.contains("withheld"))
        XCTAssertNil(try CacheCoding.decoder().decode(ProviderSnapshot.self, from: plain).withheld)
    }

    func testStoredWithheldLimitsMustBeOnesTheDecoderCouldWrite() throws {
        func limit(_ id: String, _ pool: QuotaPool, _ period: QuotaPeriod,
                   _ reason: WithheldWindow.Reason = .unavailable) throws -> WithheldWindow {
            WithheldWindow(id: try WindowID(validating: "antigravity.\(id)"), pool: pool, period: period,
                           displayLabel: "5h", reason: reason)
        }
        func week(_ used: Double, id: String = "antigravity.gemini-weekly", pool: QuotaPool? = nil) throws -> UsageWindow {
            UsageWindow(id: try WindowID(validating: id), pool: pool ?? gemini, period: .weekly, displayLabel: "wk",
                        used: try Percentage(used: used), resetsAt: now.addingTimeInterval(86_400))
        }
        func assertRejected(_ message: String, _ limits: [WithheldWindow], _ windows: [UsageWindow] = [],
                            provider: ProviderID = .antigravity, line: UInt = #line) throws {
            let stored = try snapshot(ProviderReading(windows: windows, pools: [], withheld: limits), provider: provider)
            let data = try CacheCoding.encoder().encode(stored)
            XCTAssertThrowsError(try CacheCoding.decoder().decode(ProviderSnapshot.self, from: data), line: line) { error in
                guard case DecodingError.dataCorrupted(let context) = error else {
                    return XCTFail("Expected dataCorrupted, got \(error)", line: line)
                }
                XCTAssertEqual(context.debugDescription, message, line: line)
            }
        }
        let session = try limit("gemini-5h", gemini, .session)
        let blockedSession = try limit("gemini-5h", gemini, .session, .weeklyLimitReached)
        let argon = try QuotaPool(validating: "gemini-argon-wtu")

        try assertRejected("Withheld list is empty", [])
        try assertRejected("Only Antigravity may store withheld limits (provider claude)", [session], provider: .claude)
        try assertRejected("Withheld limit antigravity.gemini-argon-wtu-5h is not a window Antigravity sends",
                           [limit("gemini-argon-wtu-5h", argon, .session)])
        try assertRejected("Withheld limit antigravity.gemini-5h should have the id antigravity.gemini-weekly",
                           [limit("gemini-5h", gemini, .weekly)])
        try assertRejected("Withheld limit antigravity.gemini-5h should have the id antigravity.3p-5h",
                           [limit("gemini-5h", threeP, .session)])
        try assertRejected("Duplicate withheld limit antigravity.gemini-5h", [session, session])
        try assertRejected("Withheld limit antigravity.gemini-5h shares its ID with a window that has a number",
                           [session], [week(80, id: "antigravity.gemini-5h")])
        try assertRejected("Withheld limit antigravity.gemini-weekly also has a number",
                           [limit("gemini-weekly", gemini, .weekly)], [week(20, id: "antigravity.other")])

        try assertRejected("Withheld limit antigravity.gemini-5h blames a weekly limit that is not used up",
                           [blockedSession], [week(99.9)])
        let noSuchWeek = "Withheld limit antigravity.gemini-5h blames a weekly limit that is not in the reading"
        try assertRejected(noSuchWeek, [blockedSession])
        try assertRejected(noSuchWeek, [blockedSession], [week(100, id: "antigravity.3p-weekly")])
        try assertRejected(noSuchWeek, [blockedSession], [week(100, pool: threeP)])
        try assertRejected("Withheld limit antigravity.gemini-weekly blames a weekly limit that is not in the reading",
                           [limit("gemini-weekly", gemini, .weekly, .weeklyLimitReached)])
    }

    // MARK: - D6. The card

    @MainActor
    private func card(_ reading: ProviderReading, readAt: Date? = nil) throws -> (CoordinatorStatusItem, PopoverProviderViewModel) {
        let (item, _, _) = RenderProbe.makeHarness(now: now, pinned: [.antigravity], onlyPinnedReaders: true)
        item.updateUI(states: [.antigravity: ProviderState(lastGood: try snapshot(reading, readAt: readAt), status: .live)])
        return (item, try XCTUnwrap(item.popoverProviders().first))
    }

    @MainActor
    func testWithheldCoreLimitsFillTheirOwnSlots() throws {
        let blocked = try decode(editing: Self.blocked)
        let (_, provider) = try card(blocked)
        XCTAssertNil(provider.statusBlock)
        let limit = try XCTUnwrap(blocked.withheld?.first)
        let slots = CoordinatorStatusItem.coreSlots(rows: provider.coreWindows, sessionReported: provider.coreSessionReported)
        XCTAssertEqual(slots.session, .row(.withheld(limit)))
        guard case .row(.active(let week)) = slots.week else { return XCTFail("Expected the week, got \(slots.week)") }
        XCTAssertEqual(week.used.used, 100)
        XCTAssertEqual(slots.rest, [])
        XCTAssertEqual(CoordinatorStatusItem.statusRowItems(session: slots.session, week: slots.week).map(\.text), ["Week exhausted"])

        let weekless = try decode(editing: ["gemini-weekly": ["disabled": true]])
        let (_, second) = try card(weekless)
        let secondSlots = CoordinatorStatusItem.coreSlots(rows: second.coreWindows, sessionReported: second.coreSessionReported)
        XCTAssertEqual(secondSlots.week, .row(.withheld(try XCTUnwrap(weekless.withheld?.first))))
        guard case .row(.active(let session)) = secondSlots.session else {
            return XCTFail("Expected the session, got \(secondSlots.session)")
        }
        XCTAssertEqual(session.used.used, 40, accuracy: 1e-9)
    }

    @MainActor
    func testWithheldWords() {
        XCTAssertEqual(SingleProviderPopoverView.withheldTitle(.weeklyLimitReached), "Weekly limit reached")
        XCTAssertEqual(SingleProviderPopoverView.withheldTitle(.unavailable), "Unavailable")
        XCTAssertEqual(
            SingleProviderPopoverView.withheldSlotAccessibilityLabel(
                providerName: "Antigravity", poolName: "Gemini Models", periodName: "5-hour session",
                reason: .weeklyLimitReached, headerAgeText: "Updated 1m ago"),
            "Antigravity, Gemini Models, 5-hour session, weekly limit reached, Updated 1m ago")
        XCTAssertEqual(
            SingleProviderPopoverView.withheldSlotAccessibilityLabel(
                providerName: "Antigravity", poolName: "Gemini Models", periodName: "Weekly",
                reason: .unavailable, headerAgeText: nil),
            "Antigravity, Gemini Models, Weekly, unavailable")
    }

    @MainActor
    func testWithheldSidePoolLimitsKeepTheirSection() throws {
        let blocked = try decode(editing: ["3p-5h": ["disabled": true], "3p-weekly": ["remainingFraction": 0]])
        let side = try XCTUnwrap(try card(blocked).1.secondaryPools.first)
        XCTAssertEqual(side.rows.first, .withheld(try XCTUnwrap(blocked.withheld?.first)))
        XCTAssertEqual(side.rows.count, 2)
        XCTAssertEqual(ids(side.windows), ["3p-weekly"], "the badge and the folded number come from the week alone")
        XCTAssertEqual(side.collapsedTitle, "Claude / GPT models · 0% left")

        // Nothing in the pool has a number. The section stays, and stays open across an update.
        let allWithheld = try decode(editing: ["3p-5h": ["disabled": true], "3p-weekly": ["disabled": true]])
        let (item, provider) = try card(allWithheld)
        let bare = try XCTUnwrap(provider.secondaryPools.first)
        XCTAssertEqual(bare.rows, try XCTUnwrap(allWithheld.withheld).map { .withheld($0) })
        XCTAssertEqual(bare.collapsedTitle, "Claude / GPT models")
        XCTAssertNil(bare.collapsedBadge)
        item.togglePoolExpanded(provider: .antigravity, pool: threeP)
        item.updateUI(states: [.antigravity: ProviderState(lastGood: try snapshot(allWithheld), status: .live)])
        XCTAssertTrue(item.isPoolExpanded(provider: .antigravity, pool: threeP))
    }

    @MainActor
    func testBlockedLimitWaitsForAReadingOnceTheWeekHasReset() throws {
        let (_, core) = try card(decode(editing: blockedPastTheWeeklyReset("gemini")))
        XCTAssertEqual(core.coreWindows, [
            .resetting(pool: gemini, period: .session), .resetting(pool: gemini, period: .weekly),
        ], "one row for each limit, and no second session row")

        let (_, side) = try card(decode(editing: blockedPastTheWeeklyReset("3p")))
        XCTAssertEqual(side.secondaryPools.first?.rows, [.resetting(pool: threeP, period: .session)])
    }

    // D6 and D6b.
    @MainActor
    func testAReadingWithOnlyWithheldLimitsIsNotExpired() throws {
        let reading = try decode(ids: ["gemini-weekly"], editing: ["gemini-weekly": ["disabled": true]])
        XCTAssertEqual(reading.windows, [])
        let (item, provider) = try card(reading)
        XCTAssertNil(provider.statusBlock)
        XCTAssertEqual(provider.coreWindows, [.withheld(try XCTUnwrap(reading.withheld?.first))])
        XCTAssertTrue(provider.hasDetails)
        XCTAssertEqual(item.settingsConnection(for: .antigravity, now: now).statusTitle, "Working")

        let (futureItem, future) = try card(reading, readAt: now.addingTimeInterval(60))
        XCTAssertNotNil(future.statusBlock)
        XCTAssertEqual(future.coreWindows, [])
        XCTAssertEqual(futureItem.settingsConnection(for: .antigravity, now: now).statusTitle, "Reading expired")
    }

    @MainActor
    func testRowsForAWithheldPoolWithNoPoolNames() throws {
        // A stored reading can lack the pool names. The withheld limits must not turn into "Resetting…" or go missing.
        let named = try decode(ids: ["gemini-weekly", "3p-weekly"],
                               editing: ["gemini-weekly": ["disabled": true], "3p-weekly": ["disabled": true]])
        let (_, provider) = try card(ProviderReading(windows: [], pools: [], withheld: named.withheld))
        let limits = try XCTUnwrap(named.withheld)
        XCTAssertNil(provider.statusBlock)
        XCTAssertEqual(provider.coreWindows, [.withheld(limits[0])])
        XCTAssertEqual(provider.secondaryPools.map(\.rows), [[.withheld(limits[1])]])

        let limit = limits[0]
        XCTAssertEqual(
            CoordinatorStatusItem.makeDisplayRows(windows: [], pools: [], showsInactiveSessionWhenAbsent: false,
                                                  withheld: [limit], now: now),
            [.withheld(limit)])
    }

    @MainActor
    func testTheSidePoolRenderIsOpen() {
        let (_, item) = RenderProbe.makeAntigravityWithheldPopover(now: now, limit: .threeP5hBlocked)
        XCTAssertTrue(item.isPoolExpanded(provider: .antigravity, pool: threeP))
    }

    // MARK: - D7. No hidden number reaches the menu bar

    @MainActor
    func testAWithheldNumberReachesNoGaugeBadgeOrNotification() throws {
        let states = [ProviderID.antigravity: ProviderState(lastGood: try snapshot(decode(editing: Self.blocked)), status: .live)]
        let corePools = [ProviderID.antigravity: gemini]
        let counted = MenuBarAttention.counted(states: states, active: [.antigravity], corePools: corePools, now: now)
        XCTAssertEqual(ids(counted.map(\.window)), ["3p-5h", "3p-weekly", "gemini-weekly"])
        XCTAssertEqual(ids(LimitNotificationRule.decide(counted: counted, records: [:], now: now).tell.map(\.window)), ["gemini-weekly"])

        guard case .exhausted(let limits) = MenuBarAttention.evaluate(
            states: states, active: [.antigravity], corePools: corePools, now: now) else {
            return XCTFail("Expected the used-up week to badge the icon")
        }
        XCTAssertEqual(limits.map(\.period), [.weekly])

        let (_, registry, _) = RenderProbe.makeHarness(now: now, pinned: [.antigravity], onlyPinnedReaders: true)
        XCTAssertEqual(MenuBarModel.headline(states: states, registry: registry, now: now)?.value.used, 100)
    }

    @MainActor
    func testAHealthySidePoolDoesNotStandInForWithheldCoreLimits() throws {
        let (_, withheldCore) = try card(decode(editing: ["gemini-5h": ["disabled": true], "gemini-weekly": ["disabled": true]]))
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: withheldCore), .noReading)

        let (_, afterReset) = try card(decode(editing: blockedPastTheWeeklyReset("gemini")))
        XCTAssertEqual(CoordinatorStatusItem.capacityCategory(for: afterReset), .available, "as after any reset")
    }

    // MARK: - D8. History

    private func makeHistory(
        _ readings: [ProviderReading],
        sessionAbsentMeansInactive: Bool = false
    ) throws -> (ProviderHistory, [Date]) {
        let times = readings.indices.map { now.addingTimeInterval(Double($0) * 300) }
        let samples = try zip(times, readings).map { t, reading in
            UsageSample(v: 1, t: t, provider: .antigravity, outcome: UsageSample.liveOutcome,
                        snapshot: try snapshot(reading, readAt: t))
        }
        let input = HistoryProviderInput(provider: .antigravity, corePool: gemini, pollInterval: 300,
                                         sessionAbsentMeansInactive: sessionAbsentMeansInactive)
        let built = UsageHistoryBuilder.build(
            samples: samples, span: .day, now: times.last!.addingTimeInterval(60), registered: [input], known: [input],
            recordingStartedAt: times[0], someHistoryUnreadable: false)
        return (try XCTUnwrap(built.providers.first), times)
    }

    func testHistoryNamesAWithheldLimitAndBreaksItsLine() throws {
        let plain = try decode()
        let blocked = try decode(editing: Self.blocked)
        for inactive in [false, true] {
            let (history, times) = try makeHistory([plain, blocked, blocked, plain], sessionAbsentMeansInactive: inactive)
            XCTAssertEqual(history.explanations, [
                .windowAbsent(window: gemini5h, label: "5h", period: .session, reason: .withheld(.weeklyLimitReached),
                              from: times[1], to: times[2]),
            ], "a withheld session is neither missing nor inactive (\(inactive))")
            XCTAssertEqual(history.lines.first { $0.window == gemini5h }?.segments.map(\.count), [1, 1])
        }
    }

    /// One withheld read between two numbers 10 minutes apart. That is not a time gap, so only the withheld read breaks it.
    func testOneWithheldReadBreaksTheLine() throws {
        let plain = try decode()
        let (history, _) = try makeHistory([plain, decode(editing: Self.blocked), plain])
        XCTAssertEqual(history.lines.first { $0.window == gemini5h }?.segments.map(\.count), [1, 1])
    }

    func testTheWeekIsOverAtItsResetAndNotBefore() throws {
        let reading = try decode(editing: Self.blocked)
        let limit = try XCTUnwrap(reading.withheld?.first)
        let reset = try XCTUnwrap(reading.windows.first { $0.id == geminiWeekly }?.resetsAt)
        XCTAssertFalse(limit.isOutdated(byResetIn: reading.windows, at: reset.addingTimeInterval(-1)))
        XCTAssertTrue(limit.isOutdated(byResetIn: reading.windows, at: reset))
        XCTAssertTrue(reading.windows.contains { $0.pool == threeP && $0.period == .weekly })
        XCTAssertFalse(limit.isOutdated(byResetIn: reading.windows.filter { $0.pool == threeP }, at: .distantFuture),
                       "another pool's week does not count")
    }

    func testHistoryNamesALimitWithheldForTheWholeSpan() throws {
        let reading = try decode(editing: ["gemini-weekly": ["disabled": true]])
        let (history, times) = try makeHistory([reading, reading])
        XCTAssertEqual(history.explanations, [
            .windowAbsent(window: geminiWeekly, label: "wk", period: .weekly, reason: .withheld(.unavailable),
                          from: times[0], to: times[1]),
        ])
        XCTAssertNil(history.lines.first { $0.window == geminiWeekly })
    }

    func testHistoryStopsBlamingAWeekThatHasReset() throws {
        let (blocked, _) = try makeHistory([decode(editing: blockedPastTheWeeklyReset("gemini"))])
        XCTAssertEqual(reason(of: gemini5h, in: blocked), .pastReset)

        // `.unavailable` names no week, so a week past its reset does not change it.
        var edits = blockedPastTheWeeklyReset("gemini")
        edits["gemini-weekly"]?["remainingFraction"] = 0.5
        let (unavailable, _) = try makeHistory([decode(editing: edits)])
        XCTAssertEqual(reason(of: gemini5h, in: unavailable), .withheld(.unavailable))
    }

    private func reason(of id: WindowID, in history: ProviderHistory) -> WindowAbsence? {
        history.explanations.lazy.compactMap { explanation -> WindowAbsence? in
            guard case .windowAbsent(id, _, _, let reason, _, _) = explanation else { return nil }
            return reason
        }.first
    }

    @MainActor
    func testHistoryWords() throws {
        func text(_ label: String, _ reason: WithheldWindow.Reason) -> String {
            HistoryWindowPresentation.explanationText(
                .windowAbsent(window: gemini5h, label: label, period: .session, reason: .withheld(reason), from: now, to: now),
                provider: .antigravity, name: "Antigravity", span: .day, timeZone: TimeZone(identifier: "UTC")!,
                spanStart: now.addingTimeInterval(-86_400))
        }
        XCTAssertTrue(text("5h", .weeklyLimitReached).hasPrefix("5h: weekly limit reached — "), text("5h", .weeklyLimitReached))
        XCTAssertTrue(text("5h", .unavailable).hasPrefix("5h unavailable — "), text("5h", .unavailable))
        XCTAssertTrue(text("wk", .unavailable).hasPrefix("wk unavailable — "), text("wk", .unavailable))

        let nothingToDraw = try decode(ids: ["gemini-weekly"], editing: ["gemini-weekly": ["disabled": true]])
        let (history, _) = try makeHistory([nothingToDraw, nothingToDraw])
        for span in [HistorySpan.day, .week] {
            XCTAssertEqual(HistoryPresentation.noDataText(for: history, span: span, spanStart: now), "No percentages in " + span.phrase)
        }

        // Once the blocking week has reset, no explanation is `.withheld`. The read still succeeded.
        let (afterReset, _) = try makeHistory([decode(editing: blockedPastTheWeeklyReset("gemini"))])
        XCTAssertEqual(afterReset.lines, [])
        XCTAssertEqual(HistoryPresentation.noDataText(for: afterReset, span: .day, spanStart: now),
                       "No percentages in the last 24 hours")

        // The same while the provider was off for part of the span, and for all of it.
        func switchedOff(from: Date, until: Date?) -> ProviderHistory {
            ProviderHistory(provider: .antigravity, isRegistered: true, canChart: true, lines: [], failures: [],
                            events: history.events, offStretches: [ProviderOffStretch(from: from, until: until)])
        }
        let spanStart = now.addingTimeInterval(-86_400)
        XCTAssertEqual(
            HistoryPresentation.noDataText(for: switchedOff(from: now.addingTimeInterval(-7200), until: now.addingTimeInterval(-3600)),
                                           span: .day, spanStart: spanStart),
            "No percentages while on")
        XCTAssertEqual(HistoryPresentation.noDataText(for: switchedOff(from: spanStart, until: nil), span: .day, spanStart: spanStart),
                       "Off for the last 24 hours")
    }
}
