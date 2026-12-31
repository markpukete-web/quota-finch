import Foundation
import UsageBarDomain

public enum AntigravityQuotaDecoder {
    private static let baseWindowIDs = AntigravityWindowIDs.base
    private static let argonWeeklyWindowID = AntigravityWindowIDs.argonWeekly
    // "Gemini 4 Argon" first appeared in the payload at 2026-10-15T22:49:02Z. On 16 Oct 2026 Mark chose to accept both
    // shapes, so that a withdrawn Argon group does not blank the card. Each shape is an exact set. Nothing else passes.
    // On 31 Dec 2026 Mark chose to show the weekly limit on plans that have no 5h limit. Before, the card failed on
    // them. Two such shapes are known. A reply with only some of its 5h buckets still fails: no plan is known to send
    // that.
    private static let acceptedWindowSets: [Set<String>] = [
        baseWindowIDs,
        baseWindowIDs.union([argonWeeklyWindowID]),
        AntigravityWindowIDs.geminiWeeklyOnly,
        AntigravityWindowIDs.bothWeeklyOnly,
    ]
    // The card lists secondary pools in snapshot order, and Mark chose Argon below "Claude / GPT models" (16 Oct 2026).
    // The order of groups in the payload is not part of the contract: a reordered payload would otherwise flip the sections.
    private static let poolOrder: [String] = ["gemini", "3p", "gemini-argon-wtu"]

    public static func decode(_ data: Data) throws -> ProviderReading {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReadFailure.invalidPayload("Antigravity quota payload is not a valid JSON dictionary")
        }

        guard let response = root["response"] as? [String: Any] else {
            throw ReadFailure.invalidPayload("Payload missing or invalid 'response' object")
        }

        guard let groups = response["groups"] as? [[String: Any]], !groups.isEmpty else {
            throw ReadFailure.invalidPayload("Payload missing, empty or invalid 'groups' array")
        }

        var windows: [UsageWindow] = []
        var disabledBuckets: [DisabledBucket] = []
        var seenWindowIDs = Set<String>()
        var seenPoolPeriods = Set<String>()
        var poolDisplayNames: [QuotaPool: String] = [:]
        var poolsInOrder: [QuotaPool] = []

        for group in groups {
            guard let groupDisplayName = group["displayName"] as? String, !groupDisplayName.isEmpty else {
                throw ReadFailure.invalidPayload("Group missing or invalid 'displayName'")
            }

            guard let buckets = group["buckets"] as? [[String: Any]], !buckets.isEmpty else {
                throw ReadFailure.invalidPayload("Group '\(groupDisplayName)' missing, empty or invalid 'buckets' array")
            }

            for bucket in buckets {
                let parsed = try parseBucket(
                    bucket: bucket,
                    groupDisplayName: groupDisplayName,
                    poolDisplayNames: &poolDisplayNames,
                    poolsInOrder: &poolsInOrder,
                    seenWindowIDs: &seenWindowIDs,
                    seenPoolPeriods: &seenPoolPeriods
                )
                switch parsed {
                case .enabled(let window): windows.append(window)
                case .disabled(let disabled): disabledBuckets.append(disabled)
                }
            }
        }

        guard acceptedWindowSets.contains(seenWindowIDs) else {
            throw ReadFailure.invalidPayload("Antigravity quota payload must contain exactly one of the expected window sets, got \(seenWindowIDs)")
        }

        // Only pools named in `poolOrder` can pass the gate above, so every force unwrap holds.
        // A pool added to `acceptedWindowSets` must be added to `poolOrder` too, or this line traps.
        let pools = poolsInOrder
            .sorted { poolOrder.firstIndex(of: $0.rawValue)! < poolOrder.firstIndex(of: $1.rawValue)! }
            .map { pool in QuotaPoolInfo(pool: pool, displayName: poolDisplayNames[pool]!) }

        // The reason needs every bucket parsed, because the order of buckets is not part of the contract.
        let withheld = disabledBuckets.map { withheldWindow(for: $0, enabledWindows: windows) }
        return ProviderReading(
            windows: applyPayloadIdleRule(to: windows),
            pools: pools,
            withheld: withheld.isEmpty ? nil : withheld
        )
    }

    private enum ParsedBucket {
        case enabled(UsageWindow)
        case disabled(DisabledBucket)
    }

    /// A bucket Antigravity marks `disabled`, identified but not read further.
    private struct DisabledBucket {
        let id: WindowID
        let pool: QuotaPool
        let period: QuotaPeriod
        let displayLabel: String
    }

    /// Only a 5h limit can be blocked by its week. The test is exactly 100% used, which the card shows as "0% left", so the
    /// reason never disagrees with the weekly row beside it. A week at 99.8% used gives `.unavailable`, which claims no cause.
    private static func withheldWindow(for bucket: DisabledBucket, enabledWindows: [UsageWindow]) -> WithheldWindow {
        let weeklyIsUsedUp = bucket.period == .session && enabledWindows.contains {
            $0.pool == bucket.pool && $0.period == .weekly && $0.used.used == 100.0
        }
        return WithheldWindow(
            id: bucket.id,
            pool: bucket.pool,
            period: bucket.period,
            displayLabel: bucket.displayLabel,
            reason: weeklyIsUsedUp ? .weeklyLimitReached : .unavailable
        )
    }

    // Antigravity's window lengths, for a window's start. They live here because the domain does no period
    // arithmetic (`UsageWindow.swift:3-5`), and this decoder is the only code that needs a start.
    private static func windowLength(of period: QuotaPeriod) -> TimeInterval {
        switch period {
        case .session: return 5 * 60 * 60
        case .weekly: return 7 * 24 * 60 * 60
        }
    }

    /// Sets each window's semantics from the whole payload (the payload rule, adopted by Mark on 16 Oct 2026).
    ///
    /// A window's start is its reset minus its length. Antigravity reports an unused window's reset as its last fetch
    /// plus the length, so every rolling window in one payload has the same start, to the second. A window that has
    /// just reset also reads 0%, but it carries on from its old boundary, so its start is earlier. A 0% window is
    /// therefore rolling unless another 0% window has a later start. Then it is chained and keeps its reset.
    ///
    /// Measured on Quota Finch's own history, 23 Sep to 15 Oct 2026 (4,158 reads): this rule was right on 8,926 of
    /// 8,936 reads at 0%. The earlier rule let 3p roll at 0% and kept Gemini's reset. It was right on 7,200. It drew
    /// 1,622 unused Gemini 5h reads as a countdown that never arrives, and called 114 chained 3p reads idle. Argon
    /// joined that rule on 16 Oct 2026, after this history.
    /// A chained 5h window lasted up to 47 min, and the one chained weekly window 16 to 19.5 h.
    ///
    /// Starts are compared exactly. Rolling starts in one payload never differed in that history, and parsed
    /// whole-second and millisecond resets give exactly equal starts. A tolerance would only call more chained windows
    /// rolling.
    ///
    /// One case stays open: a payload whose only 0% window is chained. This rule calls it rolling. It happened on 10
    /// reads in 23 days, and Mark chose on 16 Oct 2026 to leave it open rather than keep state across reads.
    /// Evidence: scratch/antigravity-idle-rule-2026-10-16/FINDING.md.
    ///
    /// That choice was for a payload with 5h windows. A weekly-only payload has at most two windows, so a dated 0%
    /// window can be the only one, and nothing in the payload then tells rolling from just reset. It stays `.unknown`:
    /// the card shows the percentage and claims neither a clock nor "rolls while idle". (Plan review, 31 Dec 2026. The
    /// 3p weekly window of 11 Oct 2026 was chained, and read as rolling once its 5h buckets were taken out.)
    ///
    /// A disabled bucket takes no part either: `windows` does not hold it.
    ///
    /// An untouched window has no reset, so it has no start and takes no part. It is already `.idleRolling` and is
    /// returned unchanged, in its place. Since 24 Nov 2026 the untouched 3p buckets carry no reset, so the rule has lost
    /// them as comparators. On Mark's history from 16 Oct to 24 Nov 2026, removing every 0% 3p reset turns 261 of 7,858
    /// reads of a chained Gemini 5h window into rolling ones (3.32%). That is one scenario, not a bound: any pool may now
    /// be untouched. Mark accepted the loss on 25 Nov 2026. Evidence: scratch/antigravity-3p-reset-2026-11-25/replay/.
    private static func applyPayloadIdleRule(to windows: [UsageWindow]) -> [UsageWindow] {
        func start(of resetsAt: Date, _ period: QuotaPeriod) -> Date {
            resetsAt.addingTimeInterval(-windowLength(of: period))
        }
        let unusedStarts = windows
            .filter { $0.used.used == 0.0 }
            .compactMap { window in window.resetsAt.map { start(of: $0, window.period) } }
        let latestUnusedStart = unusedStarts.max()
        let isWeeklyOnly = !windows.contains { $0.period == .session }
        let hasNothingToCompare = isWeeklyOnly && unusedStarts.count == 1
        return windows.map { window in
            guard let resetsAt = window.resetsAt else { return window }
            if window.used.used == 0.0 && hasNothingToCompare {
                return window.with(semantics: .unknown, resetsAt: resetsAt)
            }
            let isIdleRolling = window.used.used == 0.0 && start(of: resetsAt, window.period) == latestUnusedStart
            return window.with(semantics: isIdleRolling ? .idleRolling : .fixedBoundary, resetsAt: resetsAt)
        }
    }

    private static func parseBucket(
        bucket: [String: Any],
        groupDisplayName: String,
        poolDisplayNames: inout [QuotaPool: String],
        poolsInOrder: inout [QuotaPool],
        seenWindowIDs: inout Set<String>,
        seenPoolPeriods: inout Set<String>
    ) throws -> ParsedBucket {
        guard let windowRaw = bucket["window"] else {
            throw ReadFailure.invalidPayload("Bucket missing 'window'")
        }
        guard let windowStr = windowRaw as? String else {
            throw ReadFailure.invalidPayload("Bucket 'window' is not a string")
        }

        let period: QuotaPeriod
        let displayLabel: String
        switch windowStr {
        case "5h":
            period = .session
            displayLabel = "5h"
        case "weekly":
            period = .weekly
            displayLabel = "wk"
        default:
            throw ReadFailure.unsupportedPayload("Unrecognised window token: \(windowStr)")
        }

        guard let bucketIdRaw = bucket["bucketId"] else {
            throw ReadFailure.invalidPayload("Bucket missing 'bucketId'")
        }
        guard let bucketId = bucketIdRaw as? String, !bucketId.isEmpty else {
            throw ReadFailure.invalidPayload("Bucket 'bucketId' is not a valid non-empty string")
        }

        let expectedSuffix = "-" + windowStr
        guard bucketId.hasSuffix(expectedSuffix) else {
            throw ReadFailure.invalidPayload("bucketId '\(bucketId)' does not end with expected suffix '\(expectedSuffix)'")
        }

        let poolSlugCandidate = String(bucketId.dropLast(expectedSuffix.count))
        guard !poolSlugCandidate.isEmpty else {
            throw ReadFailure.invalidPayload("Empty pool slug in bucketId '\(bucketId)'")
        }

        let pool: QuotaPool
        do {
            pool = try QuotaPool(validating: poolSlugCandidate)
        } catch {
            throw ReadFailure.invalidPayload("Invalid pool identifier '\(poolSlugCandidate)': \(error)")
        }

        let windowIDStr = "antigravity." + bucketId
        let windowID: WindowID
        do {
            windowID = try WindowID(validating: windowIDStr)
        } catch {
            throw ReadFailure.invalidPayload("Invalid window identifier '\(windowIDStr)': \(error)")
        }

        guard seenWindowIDs.insert(windowIDStr).inserted else {
            throw ReadFailure.invalidPayload("Duplicate bucketId '\(bucketId)' in payload")
        }

        let poolPeriodKey = "\(pool.rawValue):\(period.rawValue)"
        guard seenPoolPeriods.insert(poolPeriodKey).inserted else {
            throw ReadFailure.invalidPayload("Multiple buckets for pool '\(pool.rawValue)' and period '\(period.rawValue)'")
        }

        if let existingDisplayName = poolDisplayNames[pool] {
            guard existingDisplayName == groupDisplayName else {
                throw ReadFailure.invalidPayload("Conflicting group display name for pool '\(pool.rawValue)': '\(existingDisplayName)' vs '\(groupDisplayName)'")
            }
        } else {
            poolDisplayNames[pool] = groupDisplayName
            poolsInOrder.append(pool)
        }

        // Antigravity's own Settings hide the percentage of a disabled bucket (SURVEY.md, `rOr` and `g2a`). Its fraction and
        // reset are not read, because nothing from them is published. It has passed every identity check above, and it
        // counts towards the exact window set.
        if try isDisabled(bucket, bucketId: bucketId) {
            return .disabled(DisabledBucket(id: windowID, pool: pool, period: period, displayLabel: displayLabel))
        }

        guard let fractionNum = bucket["remainingFraction"] as? NSNumber,
              CFGetTypeID(fractionNum as CFTypeRef) != CFBooleanGetTypeID() else {
            throw ReadFailure.invalidPayload("Bucket '\(bucketId)' missing or invalid remainingFraction (boolean rejected)")
        }
        let fraction = fractionNum.doubleValue

        let usedPercentage: Percentage
        do {
            usedPercentage = try PercentageConversion.usedFromRemainingFraction(fraction)
        } catch {
            throw ReadFailure.invalidPayload("Bucket '\(bucketId)' remainingFraction \(fraction) out of range: \(error)")
        }

        // Three reset cases, kept apart. An absent key at exactly 1 is an untouched window: since 24 Nov 2026
        // Antigravity leaves the reset out of a bucket nobody has used. "Exactly 1" means the literal parses to the
        // Double 1.0. An absent key below 1 is a used window with no boundary, which fails. A null or non-string value
        // is malformed, not absent: `bucket["resetTime"]` is NSNull for null, so the test is on the key.
        guard bucket.keys.contains("resetTime") else {
            guard fraction == 1.0 else {
                throw ReadFailure.invalidPayload("Bucket '\(bucketId)' has no resetTime but is in use (remainingFraction \(fraction))")
            }
            return .enabled(UsageWindow.untouched(
                id: windowID, pool: pool, period: period, displayLabel: displayLabel, length: windowLength(of: period)
            ))
        }
        guard let resetTimeStr = bucket["resetTime"] as? String else {
            throw ReadFailure.invalidPayload("Bucket '\(bucketId)' resetTime is not a string")
        }

        let resetTime: Date
        do {
            resetTime = try ProviderTimestamp.parse(resetTimeStr)
        } catch {
            throw ReadFailure.invalidPayload("Bucket '\(bucketId)' unparseable resetTime '\(resetTimeStr)': \(error)")
        }

        // The payload rule in `applyPayloadIdleRule` sets the real value once every bucket is parsed. `.unknown` draws
        // no reset, so a window the rule cannot settle shows no clock rather than a wrong one.
        let semantics: WindowSemantics = .unknown

        return .enabled(UsageWindow(
            id: windowID,
            pool: pool,
            period: period,
            displayLabel: displayLabel,
            used: usedPercentage,
            resetsAt: resetTime,
            semantics: semantics,
            length: windowLength(of: period)
        ))
    }

    /// Absent means enabled. The type is checked because `1 as? Bool` succeeds: `JSONSerialization` gives an NSNumber for
    /// both a number and a boolean.
    private static func isDisabled(_ bucket: [String: Any], bucketId: String) throws -> Bool {
        guard let raw = bucket["disabled"] else { return false }
        guard let flag = raw as? NSNumber, CFGetTypeID(flag as CFTypeRef) == CFBooleanGetTypeID() else {
            throw ReadFailure.invalidPayload("Bucket '\(bucketId)' disabled is not a boolean")
        }
        return flag.boolValue
    }
}

private extension UsageWindow {
    /// A dated window with new semantics. The caller passes the reset it has already unwrapped. Every other field,
    /// the length included, is kept: a dropped length would remove the pace tick from every Antigravity window.
    func with(semantics: WindowSemantics, resetsAt: Date) -> UsageWindow {
        UsageWindow(
            id: id,
            pool: pool,
            period: period,
            displayLabel: displayLabel,
            used: used,
            resetsAt: resetsAt,
            semantics: semantics,
            length: length
        )
    }
}
