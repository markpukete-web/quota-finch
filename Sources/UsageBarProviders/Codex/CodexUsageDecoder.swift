import CryptoKit
import Foundation
import UsageBarDomain

public enum CodexUsageDecoder {
    private static let primaryWindowID = try! WindowID(validating: "codex.primary")
    private static let secondaryWindowID = try! WindowID(validating: "codex.secondary")
    private static let baseModelInferenceWindowID = try! WindowID(validating: "codex.base-model-inference.weekly")
    static let subscriptionPoolID = try! QuotaPool(validating: "codex.subscription")
    private static let baseModelInferencePoolID = try! QuotaPool(validating: "codex.base-model-inference")

    private struct AdditionalEntryNumerics {
        var primaryDuration: Int64?
        var primaryResetAt: Int64?
        var primaryResetAfter: Int64?
        var secondaryDuration: Int64?
        var secondaryResetAt: Int64?
        var secondaryResetAfter: Int64?
    }

    private struct ExtractedWindowNumerics {
        var rootPrimaryDuration: Int64?
        var rootPrimaryResetAt: Int64?
        var rootPrimaryResetAfter: Int64?
        var rootSecondaryDuration: Int64?
        var rootSecondaryResetAt: Int64?
        var rootSecondaryResetAfter: Int64?
        var additionalEntries: [AdditionalEntryNumerics] = []
    }

    /// One window's values as D1 compared them, kept for the `[CODEX-D1]` line in `decode`.
    ///
    /// The scanner's integer and Foundation's number for `reset_after_seconds` come from separate parsers and stay
    /// separate. `reset_after_seconds=absent` beside a number in `json_reset_after_seconds` means the scanner lost the
    /// key. Two values that differ as numbers mean the parsers disagree. Compare them as numbers, because Foundation
    /// may print a large one in exponent form. Either is a different fault from Codex sending another value.
    private struct D1Record {
        let windowName: String
        let isBase: Bool
        let window: UsageWindow
        let usedText: String
        let exactResetAfter: Int64?
        let jsonResetAfter: NSNumber?
        let exactDuration: Int64
        let exactResetAt: Int64

        /// At 0% but not marked unused: a miss, or a window that started and still reads 0%. The next read can tell
        /// them apart when it is also at 0%.
        var triggers: Bool { window.used == .zero && window.semantics == .fixedBoundary }

        var text: String {
            "\(windowName) used_percent=\(usedText)"
                + " reset_after_seconds=\(exactResetAfter.map { String($0) } ?? "absent")"
                + " json_reset_after_seconds=\(jsonResetAfter?.stringValue ?? "absent")"
                + " limit_window_seconds=\(exactDuration) reset_at=\(exactResetAt)"
                + " semantics=\(window.semantics.rawValue)"
        }
    }

    public static func decode(
        _ data: Data,
        expectedAccountScope: CredentialFingerprint,
        onDiagnostic: (String) -> Void = { _ in }
    ) throws -> ProviderReading {
        let numerics = try validatePayloadStructureAndExtractNumerics(data)

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReadFailure.invalidPayload("Codex usage payload is not a valid JSON dictionary")
        }

        // Validate response account_id against expected account scope if present
        if let rawAccount = root["account_id"] {
            guard let accountStr = rawAccount as? String else {
                throw ReadFailure.invalidPayload("Invalid account_id in response")
            }
            let responseFingerprint = CredentialFingerprint(of: SecretString(accountStr))
            guard responseFingerprint == expectedAccountScope else {
                throw ReadFailure.invalidPayload("Response account scope does not match requested account")
            }
        }

        // code_review_rate_limit: must be null or absent
        if let rawCodeReview = root["code_review_rate_limit"], !(rawCodeReview is NSNull) {
            throw ReadFailure.unsupportedPayload("Non-null code_review_rate_limit is unsupported")
        }

        // Absent or null never blocks the quota windows (MULTI-PROVIDER-DESIGN.md:645);
        // present and malformed rejects the whole snapshot, as code_review_rate_limit does
        // (plan 2026-10-07-codex-credit-balance.md, 7 Oct 2026).
        let credits: CreditBalance?
        if let rawCredits = root["credits"] {
            if rawCredits is NSNull {
                credits = nil
            } else {
                guard let creditsDict = rawCredits as? [String: Any] else {
                    throw ReadFailure.invalidPayload("Invalid credits object")
                }

                guard let rawHasCredits = creditsDict["has_credits"],
                      isJSONBoolean(rawHasCredits),
                      let hasCredits = rawHasCredits as? Bool else {
                    throw ReadFailure.invalidPayload("Invalid credits.has_credits")
                }

                guard let rawUnlimited = creditsDict["unlimited"],
                      isJSONBoolean(rawUnlimited),
                      let unlimited = rawUnlimited as? Bool else {
                    throw ReadFailure.invalidPayload("Invalid credits.unlimited")
                }

                if let rawOverage = creditsDict["overage_limit_reached"], !(rawOverage is NSNull) {
                    guard isJSONBoolean(rawOverage) else {
                        throw ReadFailure.invalidPayload("Invalid credits.overage_limit_reached")
                    }
                }

                let balanceStr: String?
                if let rawBalance = creditsDict["balance"], !(rawBalance is NSNull) {
                    guard let str = rawBalance as? String, CreditBalance.isValidBalance(str) else {
                        throw ReadFailure.invalidPayload("Invalid credits.balance")
                    }
                    balanceStr = str
                } else {
                    balanceStr = nil
                }

                if unlimited {
                    credits = .unlimited
                } else if hasCredits {
                    if let balanceStr = balanceStr {
                        credits = .balance(balanceStr)
                    } else {
                        credits = .notReported
                    }
                } else {
                    credits = .noCredits
                }
            }
        } else {
            credits = nil
        }

        let allowedRateLimitKeys: Set<String> = ["allowed", "limit_reached", "primary_window", "secondary_window"]
        let allowedWindowKeys: Set<String> = ["limit_window_seconds", "reset_after_seconds", "reset_at", "used_percent"]

        // Base rate_limit object validation
        guard let rateLimit = root["rate_limit"] as? [String: Any] else {
            throw ReadFailure.invalidPayload("Payload missing or invalid 'rate_limit' object")
        }
        guard Set(rateLimit.keys).isSubset(of: allowedRateLimitKeys) else {
            throw ReadFailure.unsupportedPayload("Unrecognised keys in rate_limit")
        }

        let rawRootPrimary = rateLimit["primary_window"]
        let rawRootSecondary = rateLimit["secondary_window"]

        let hasRootPrimary = rawRootPrimary != nil && !(rawRootPrimary is NSNull)
        let hasRootSecondary = rawRootSecondary != nil && !(rawRootSecondary is NSNull)

        guard hasRootPrimary || hasRootSecondary else {
            throw ReadFailure.invalidPayload("Neither primary_window nor secondary_window present in base rate_limit")
        }

        let rootPrimaryDict: [String: Any]?
        if hasRootPrimary {
            guard let dict = rawRootPrimary as? [String: Any] else {
                throw ReadFailure.invalidPayload("primary_window in base rate_limit is not a JSON dictionary")
            }
            guard dict["limit_window_seconds"] != nil, dict["used_percent"] != nil, dict["reset_at"] != nil else {
                throw ReadFailure.invalidPayload("Missing required fields in primary_window")
            }
            guard Set(dict.keys).isSubset(of: allowedWindowKeys) else {
                throw ReadFailure.unsupportedPayload("Unrecognised keys in primary_window")
            }
            rootPrimaryDict = dict
        } else {
            rootPrimaryDict = nil
        }

        let rootSecondaryDict: [String: Any]?
        if hasRootSecondary {
            guard let dict = rawRootSecondary as? [String: Any] else {
                throw ReadFailure.invalidPayload("secondary_window in base rate_limit is not a JSON dictionary")
            }
            guard dict["limit_window_seconds"] != nil, dict["used_percent"] != nil, dict["reset_at"] != nil else {
                throw ReadFailure.invalidPayload("Missing required fields in secondary_window")
            }
            guard Set(dict.keys).isSubset(of: allowedWindowKeys) else {
                throw ReadFailure.unsupportedPayload("Unrecognised keys in secondary_window")
            }
            rootSecondaryDict = dict
        } else {
            rootSecondaryDict = nil
        }

        var baseSessionWindow: UsageWindow? = nil
        var baseWeeklyWindow: UsageWindow? = nil
        var d1Records: [D1Record] = []

        func parseBaseSlot(
            dict: [String: Any],
            slotName: String,
            exactDuration: Int64?,
            exactResetAt: Int64?,
            exactResetAfter: Int64?
        ) throws {
            guard let exactDuration = exactDuration else {
                throw ReadFailure.invalidPayload("Window \(slotName) missing limit_window_seconds")
            }
            if exactDuration == 18_000 {
                guard baseSessionWindow == nil else {
                    throw ReadFailure.unsupportedPayload("Duplicate window duration in base rate_limit")
                }
                baseSessionWindow = try parseWindow(
                    dict: dict,
                    id: primaryWindowID,
                    pool: subscriptionPoolID,
                    period: .session,
                    label: "5h",
                    expectedDuration: 18_000,
                    windowName: slotName,
                    exactDuration: exactDuration,
                    exactResetAt: exactResetAt,
                    exactResetAfter: exactResetAfter,
                    d1Records: &d1Records
                )
            } else if exactDuration == 604_800 {
                guard baseWeeklyWindow == nil else {
                    throw ReadFailure.unsupportedPayload("Duplicate window duration in base rate_limit")
                }
                baseWeeklyWindow = try parseWindow(
                    dict: dict,
                    id: secondaryWindowID,
                    pool: subscriptionPoolID,
                    period: .weekly,
                    label: "7d",
                    expectedDuration: 604_800,
                    windowName: slotName,
                    exactDuration: exactDuration,
                    exactResetAt: exactResetAt,
                    exactResetAfter: exactResetAfter,
                    d1Records: &d1Records
                )
            } else {
                throw ReadFailure.unsupportedPayload("Unsupported window duration in base rate_limit")
            }
        }

        if let primaryDict = rootPrimaryDict {
            try parseBaseSlot(
                dict: primaryDict,
                slotName: "primary_window",
                exactDuration: numerics.rootPrimaryDuration,
                exactResetAt: numerics.rootPrimaryResetAt,
                exactResetAfter: numerics.rootPrimaryResetAfter
            )
        }
        if let secondaryDict = rootSecondaryDict {
            try parseBaseSlot(
                dict: secondaryDict,
                slotName: "secondary_window",
                exactDuration: numerics.rootSecondaryDuration,
                exactResetAt: numerics.rootSecondaryResetAt,
                exactResetAfter: numerics.rootSecondaryResetAfter
            )
        }

        var baseWindows: [UsageWindow] = []
        if let s = baseSessionWindow {
            baseWindows.append(s)
        }
        if let w = baseWeeklyWindow {
            baseWindows.append(w)
        }

        var additionalPoolInfos: [QuotaPoolInfo] = []
        var additionalPoolWindows: [QuotaPool: [UsageWindow]] = [:]

        // additional_rate_limits: absent, null, or empty array [] are equivalent absence.
        if let rawAdditional = root["additional_rate_limits"], !(rawAdditional is NSNull) {
            guard let additionalArray = rawAdditional as? [Any] else {
                throw ReadFailure.invalidPayload("additional_rate_limits is not a JSON array")
            }
            for entryObj in additionalArray {
                guard entryObj is [String: Any] else {
                    throw ReadFailure.invalidPayload("additional_rate_limits element is not a JSON dictionary")
                }
            }
            guard additionalArray.count == numerics.additionalEntries.count else {
                throw ReadFailure.invalidPayload("additional_rate_limits element count does not match extracted records")
            }

            var seenCanonicalFeatureBytes: Set<Data> = []
            var seenPoolIDs: Set<QuotaPool> = []
            var seenWindowIDs: Set<WindowID> = []

            for (entryIndex, entryObj) in additionalArray.enumerated() {
                guard let bucketDict = entryObj as? [String: Any] else {
                    throw ReadFailure.invalidPayload("additional_rate_limits element is not a JSON dictionary")
                }
                let entryNumerics = numerics.additionalEntries[entryIndex]

                guard let rawFeature = bucketDict["metered_feature"] else {
                    throw ReadFailure.invalidPayload("Missing 'metered_feature' in additional_rate_limits entry")
                }
                guard let featureStr = rawFeature as? String, !featureStr.isEmpty else {
                    throw ReadFailure.invalidPayload("metered_feature must be a non-empty string")
                }
                let hasWhitespaceOrControl = featureStr.unicodeScalars.contains { scalar in
                    CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.controlCharacters.contains(scalar)
                }
                guard !hasWhitespaceOrControl else {
                    throw ReadFailure.invalidPayload("metered_feature contains whitespace, newline, or control characters")
                }

                let canonicalFeatureBytes: Data
                let isBaseModelInference: Bool
                let poolID: QuotaPool
                let sessionWindowID: WindowID
                let weeklyWindowID: WindowID

                if featureStr == "base_model_inference" || featureStr == "base-model-inference" {
                    canonicalFeatureBytes = Data("base-model-inference".utf8)
                    isBaseModelInference = true
                    poolID = baseModelInferencePoolID
                    sessionWindowID = try! WindowID(validating: "codex.base-model-inference.session")
                    weeklyWindowID = baseModelInferenceWindowID
                } else {
                    let featureBytes = Data(featureStr.utf8)
                    canonicalFeatureBytes = featureBytes
                    isBaseModelInference = false
                    let digest = SHA256.hash(data: featureBytes)
                    let hexStr = digest.map { String(format: "%02x", $0) }.joined()
                    let hash40 = String(hexStr.prefix(40))
                    let poolRaw = "codex.extra." + hash40
                    guard let pID = try? QuotaPool(validating: poolRaw),
                          let sID = try? WindowID(validating: poolRaw + ".session"),
                          let wID = try? WindowID(validating: poolRaw + ".weekly") else {
                        throw ReadFailure.invalidPayload("Generated invalid pool or window identifier")
                    }
                    poolID = pID
                    sessionWindowID = sID
                    weeklyWindowID = wID
                }

                guard !seenCanonicalFeatureBytes.contains(canonicalFeatureBytes) else {
                    throw ReadFailure.invalidPayload("Duplicate metered_feature in additional_rate_limits")
                }
                seenCanonicalFeatureBytes.insert(canonicalFeatureBytes)

                guard !seenPoolIDs.contains(poolID) else {
                    throw ReadFailure.invalidPayload("Duplicate pool identifier generated")
                }
                seenPoolIDs.insert(poolID)

                var candidateName: String? = nil
                if let rawName = bucketDict["limit_name"], !(rawName is NSNull) {
                    guard let str = rawName as? String else {
                        throw ReadFailure.invalidPayload("limit_name is not a string")
                    }
                    candidateName = str
                }

                let displayName: String
                if let rawCandidate = candidateName {
                    let sanitized = sanitizeDisplayString(rawCandidate)
                    if !sanitized.isEmpty {
                        displayName = sanitized
                    } else if isBaseModelInference {
                        displayName = "Codex base-model inference"
                    } else {
                        displayName = sanitizeDisplayString(featureStr)
                    }
                } else if isBaseModelInference {
                    displayName = "Codex base-model inference"
                } else {
                    displayName = sanitizeDisplayString(featureStr)
                }

                guard let addRateLimit = bucketDict["rate_limit"] as? [String: Any] else {
                    throw ReadFailure.invalidPayload("Payload missing or invalid 'rate_limit' in additional_rate_limits")
                }
                guard Set(addRateLimit.keys).isSubset(of: allowedRateLimitKeys) else {
                    throw ReadFailure.unsupportedPayload("Unrecognised keys in additional rate_limit")
                }

                let rawAddPrimary = addRateLimit["primary_window"]
                let rawAddSecondary = addRateLimit["secondary_window"]
                let hasAddPrimary = rawAddPrimary != nil && !(rawAddPrimary is NSNull)
                let hasAddSecondary = rawAddSecondary != nil && !(rawAddSecondary is NSNull)

                guard hasAddPrimary || hasAddSecondary else {
                    throw ReadFailure.invalidPayload("Neither primary_window nor secondary_window present in additional rate limit")
                }

                var addSessionWindow: UsageWindow? = nil
                var addWeeklyWindow: UsageWindow? = nil

                func parseAddSlot(
                    rawSlot: Any,
                    slotName: String,
                    exactDuration: Int64?,
                    exactResetAt: Int64?,
                    exactResetAfter: Int64?
                ) throws {
                    guard let dict = rawSlot as? [String: Any] else {
                        throw ReadFailure.invalidPayload("\(slotName) in additional rate limit is not a JSON dictionary")
                    }
                    guard dict["limit_window_seconds"] != nil, dict["used_percent"] != nil, dict["reset_at"] != nil else {
                        throw ReadFailure.invalidPayload("Missing required fields in additional \(slotName)")
                    }
                    guard Set(dict.keys).isSubset(of: allowedWindowKeys) else {
                        throw ReadFailure.unsupportedPayload("Unrecognised keys in additional \(slotName)")
                    }
                    guard let exactDuration = exactDuration else {
                        throw ReadFailure.invalidPayload("Window additional_rate_limits[\(entryIndex)].\(slotName) missing limit_window_seconds")
                    }
                    if exactDuration == 18_000 {
                        guard addSessionWindow == nil else {
                            throw ReadFailure.unsupportedPayload("Duplicate window duration in additional rate limit")
                        }
                        guard !seenWindowIDs.contains(sessionWindowID) else {
                            throw ReadFailure.invalidPayload("Duplicate window identifier generated")
                        }
                        seenWindowIDs.insert(sessionWindowID)
                        addSessionWindow = try parseWindow(
                            dict: dict,
                            id: sessionWindowID,
                            pool: poolID,
                            period: .session,
                            label: "5h",
                            expectedDuration: 18_000,
                            windowName: "additional_rate_limits[\(entryIndex)].\(slotName)",
                            exactDuration: exactDuration,
                            exactResetAt: exactResetAt,
                            exactResetAfter: exactResetAfter,
                            d1Records: &d1Records
                        )
                    } else if exactDuration == 604_800 {
                        guard addWeeklyWindow == nil else {
                            throw ReadFailure.unsupportedPayload("Duplicate window duration in additional rate limit")
                        }
                        guard !seenWindowIDs.contains(weeklyWindowID) else {
                            throw ReadFailure.invalidPayload("Duplicate window identifier generated")
                        }
                        seenWindowIDs.insert(weeklyWindowID)
                        addWeeklyWindow = try parseWindow(
                            dict: dict,
                            id: weeklyWindowID,
                            pool: poolID,
                            period: .weekly,
                            label: "7d",
                            expectedDuration: 604_800,
                            windowName: "additional_rate_limits[\(entryIndex)].\(slotName)",
                            exactDuration: exactDuration,
                            exactResetAt: exactResetAt,
                            exactResetAfter: exactResetAfter,
                            d1Records: &d1Records
                        )
                    } else {
                        throw ReadFailure.unsupportedPayload("Unsupported window duration in additional rate limit")
                    }
                }

                if hasAddPrimary {
                    try parseAddSlot(
                        rawSlot: rawAddPrimary!,
                        slotName: "primary_window",
                        exactDuration: entryNumerics.primaryDuration,
                        exactResetAt: entryNumerics.primaryResetAt,
                        exactResetAfter: entryNumerics.primaryResetAfter
                    )
                }
                if hasAddSecondary {
                    try parseAddSlot(
                        rawSlot: rawAddSecondary!,
                        slotName: "secondary_window",
                        exactDuration: entryNumerics.secondaryDuration,
                        exactResetAt: entryNumerics.secondaryResetAt,
                        exactResetAfter: entryNumerics.secondaryResetAfter
                    )
                }

                var poolWindows: [UsageWindow] = []
                if let s = addSessionWindow {
                    poolWindows.append(s)
                }
                if let w = addWeeklyWindow {
                    poolWindows.append(w)
                }
                additionalPoolWindows[poolID] = poolWindows
                additionalPoolInfos.append(QuotaPoolInfo(pool: poolID, displayName: displayName))
            }
        }

        additionalPoolInfos.sort { $0.pool.rawValue < $1.pool.rawValue }

        var allWindows: [UsageWindow] = baseWindows
        for poolInfo in additionalPoolInfos {
            if let wins = additionalPoolWindows[poolInfo.pool] {
                allWindows.append(contentsOf: wins)
            }
        }

        let allPools: [QuotaPoolInfo] = [
            QuotaPoolInfo(pool: subscriptionPoolID, displayName: "Codex subscription")
        ] + additionalPoolInfos

        // D1 missed 2 of 132 unused 5-hour read pairs after the 15 Dec install. In 367 captures of the same request the
        // session window was at 0% with `reset_after_seconds` exactly 18,000 every time. The capture tool did not
        // record the decoder's semantics, so it could not show what the app saw on a miss. Only the app can. Written
        // after the last check that can throw: a response that fails stores no read, so its line would pair with
        // nothing. Both base windows always go in, because the 15 Dec rounding check needs `reset_at` minus
        // `reset_after_seconds` from both, from one response. Additional windows go in only when they trigger, so
        // windows that did not trigger never lengthen the line.
        // Plan: docs/superpowers/plans/2026-12-16-codex-d1-miss-record.md.
        if d1Records.contains(where: \.triggers) {
            let entries = d1Records.filter { $0.isBase || $0.triggers }.map(\.text)
            onDiagnostic("[CODEX-D1] " + entries.joined(separator: "; "))
        }

        return ProviderReading(
            windows: allWindows,
            pools: allPools,
            credits: credits
        )
    }

    private enum ArrayScope: Equatable {
        case additionalRateLimits
        case generic
    }

    private enum ObjectScope: Equatable {
        case root
        case rootRateLimit
        case rootCredits
        case rootPrimaryWindow
        case rootSecondaryWindow
        case additionalRateLimitEntry(entryIndex: Int)
        case additionalRateLimit(entryIndex: Int)
        case additionalPrimaryWindow(entryIndex: Int)
        case additionalSecondaryWindow(entryIndex: Int)
        case ignored
    }

    private enum JSONContainer {
        case object(scope: ObjectScope, selectedKeys: Set<String>)
        case array(scope: ArrayScope)
    }

    private static func validatePayloadStructureAndExtractNumerics(_ data: Data) throws -> ExtractedWindowNumerics {
        var containers: [JSONContainer] = []
        var pendingKey: String? = nil
        var index = data.startIndex
        let end = data.endIndex
        var numerics = ExtractedWindowNumerics()

        while index < end {
            let byte = data[index]
            if byte == UInt8(ascii: "{") {
                let scope: ObjectScope
                if containers.isEmpty {
                    scope = .root
                } else {
                    switch containers.last! {
                    case .object(let parentScope, _):
                        switch parentScope {
                        case .root:
                            if pendingKey == "rate_limit" {
                                scope = .rootRateLimit
                            } else if pendingKey == "credits" {
                                scope = .rootCredits
                            } else {
                                scope = .ignored
                            }
                        case .rootRateLimit:
                            if pendingKey == "primary_window" {
                                scope = .rootPrimaryWindow
                            } else if pendingKey == "secondary_window" {
                                scope = .rootSecondaryWindow
                            } else {
                                scope = .ignored
                            }
                        case .additionalRateLimitEntry(let entryIndex):
                            if pendingKey == "rate_limit" {
                                scope = .additionalRateLimit(entryIndex: entryIndex)
                            } else {
                                scope = .ignored
                            }
                        case .additionalRateLimit(let entryIndex):
                            if pendingKey == "primary_window" {
                                scope = .additionalPrimaryWindow(entryIndex: entryIndex)
                            } else if pendingKey == "secondary_window" {
                                scope = .additionalSecondaryWindow(entryIndex: entryIndex)
                            } else {
                                scope = .ignored
                            }
                        case .rootPrimaryWindow, .rootSecondaryWindow, .additionalPrimaryWindow, .additionalSecondaryWindow, .rootCredits, .ignored:
                            scope = .ignored
                        }
                    case .array(let arrayScope):
                        switch arrayScope {
                        case .additionalRateLimits:
                            let entryIndex = numerics.additionalEntries.count
                            numerics.additionalEntries.append(AdditionalEntryNumerics())
                            scope = .additionalRateLimitEntry(entryIndex: entryIndex)
                        case .generic:
                            scope = .ignored
                        }
                    }
                }
                containers.append(.object(scope: scope, selectedKeys: []))
                pendingKey = nil
                index = data.index(after: index)
            } else if byte == UInt8(ascii: "}") {
                guard case .object? = containers.popLast() else {
                    throw ReadFailure.invalidPayload("Mismatched braces in JSON payload")
                }
                pendingKey = nil
                index = data.index(after: index)
            } else if byte == UInt8(ascii: "[") {
                let arrayScope: ArrayScope
                if let last = containers.last, case .object(let parentScope, _) = last, parentScope == .root, pendingKey == "additional_rate_limits" {
                    arrayScope = .additionalRateLimits
                } else {
                    arrayScope = .generic
                }
                containers.append(.array(scope: arrayScope))
                pendingKey = nil
                index = data.index(after: index)
            } else if byte == UInt8(ascii: "]") {
                guard case .array? = containers.popLast() else {
                    throw ReadFailure.invalidPayload("Mismatched brackets in JSON payload")
                }
                pendingKey = nil
                index = data.index(after: index)
            } else if byte == UInt8(ascii: ",") {
                pendingKey = nil
                index = data.index(after: index)
            } else if byte == UInt8(ascii: "\"") {
                let stringStart = data.index(after: index)
                var curr = stringStart
                var escaped = false
                while curr < end {
                    let b = data[curr]
                    if escaped {
                        escaped = false
                    } else if b == UInt8(ascii: "\\") {
                        escaped = true
                    } else if b == UInt8(ascii: "\"") {
                        break
                    }
                    curr = data.index(after: curr)
                }
                guard curr < end else {
                    throw ReadFailure.invalidPayload("Unterminated string in JSON payload")
                }
                let strData = data[stringStart..<curr]
                index = data.index(after: curr)

                // Check if string is an object key (followed by optional whitespace then ':')
                var lookahead = index
                while lookahead < end && (data[lookahead] == UInt8(ascii: " ") || data[lookahead] == UInt8(ascii: "\t") || data[lookahead] == UInt8(ascii: "\n") || data[lookahead] == UInt8(ascii: "\r")) {
                    lookahead = data.index(after: lookahead)
                }
                if lookahead < end && data[lookahead] == UInt8(ascii: ":") {
                    let keyStr = try unescapeJSONString(strData)
                    if case .object(let currentScope, var keys) = containers.last {
                        pendingKey = keyStr
                        let isSelectedKey: Bool
                        switch currentScope {
                        case .root:
                            isSelectedKey = (keyStr == "account_id" || keyStr == "rate_limit" || keyStr == "code_review_rate_limit" || keyStr == "additional_rate_limits" || keyStr == "credits")
                        case .rootCredits:
                            isSelectedKey = (keyStr == "balance" || keyStr == "has_credits" || keyStr == "unlimited" || keyStr == "overage_limit_reached")
                        case .rootRateLimit:
                            isSelectedKey = (keyStr == "primary_window" || keyStr == "secondary_window" || keyStr == "allowed" || keyStr == "limit_reached")
                        case .rootPrimaryWindow, .rootSecondaryWindow:
                            isSelectedKey = (keyStr == "limit_window_seconds" || keyStr == "used_percent" || keyStr == "reset_at" || keyStr == "reset_after_seconds")
                        case .additionalRateLimitEntry:
                            isSelectedKey = (keyStr == "limit_name" || keyStr == "metered_feature" || keyStr == "rate_limit")
                        case .additionalRateLimit:
                            isSelectedKey = (keyStr == "primary_window" || keyStr == "secondary_window" || keyStr == "allowed" || keyStr == "limit_reached")
                        case .additionalPrimaryWindow, .additionalSecondaryWindow:
                            isSelectedKey = (keyStr == "limit_window_seconds" || keyStr == "used_percent" || keyStr == "reset_at" || keyStr == "reset_after_seconds")
                        case .ignored:
                            isSelectedKey = false
                        }

                        if isSelectedKey {
                            if keys.contains(keyStr) {
                                throw ReadFailure.invalidPayload("Duplicate key in JSON object")
                            }
                            keys.insert(keyStr)
                            containers[containers.count - 1] = .object(scope: currentScope, selectedKeys: keys)

                            // For selected integral fields, extract and parse the exact raw numeric token
                            let isWindowScope: Bool
                            switch currentScope {
                            case .rootPrimaryWindow, .rootSecondaryWindow, .additionalPrimaryWindow, .additionalSecondaryWindow:
                                isWindowScope = true
                            default:
                                isWindowScope = false
                            }

                            // `reset_after_seconds` is read the same strict way since 14 Dec 2026: D1 compares it with the
                            // window's length, so a malformed one rejects the snapshot like any other structural fault.
                            if isWindowScope && (keyStr == "limit_window_seconds" || keyStr == "reset_at" || keyStr == "reset_after_seconds") {
                                var valIdx = data.index(after: lookahead)
                                while valIdx < end && (data[valIdx] == UInt8(ascii: " ") || data[valIdx] == UInt8(ascii: "\t") || data[valIdx] == UInt8(ascii: "\n") || data[valIdx] == UInt8(ascii: "\r")) {
                                    valIdx = data.index(after: valIdx)
                                }
                                var numEnd = valIdx
                                while numEnd < end && data[numEnd] != UInt8(ascii: ",") && data[numEnd] != UInt8(ascii: "}") && data[numEnd] != UInt8(ascii: "]") && data[numEnd] != UInt8(ascii: " ") && data[numEnd] != UInt8(ascii: "\t") && data[numEnd] != UInt8(ascii: "\n") && data[numEnd] != UInt8(ascii: "\r") {
                                    numEnd = data.index(after: numEnd)
                                }
                                let token = data[valIdx..<numEnd]
                                let parsedInt = try parseExactJSONInteger(tokenBytes: token, fieldName: keyStr)
                                switch (currentScope, keyStr) {
                                case (.rootPrimaryWindow, "limit_window_seconds"):
                                    numerics.rootPrimaryDuration = parsedInt
                                case (.rootPrimaryWindow, "reset_at"):
                                    numerics.rootPrimaryResetAt = parsedInt
                                case (.rootPrimaryWindow, "reset_after_seconds"):
                                    numerics.rootPrimaryResetAfter = parsedInt
                                case (.rootSecondaryWindow, "limit_window_seconds"):
                                    numerics.rootSecondaryDuration = parsedInt
                                case (.rootSecondaryWindow, "reset_at"):
                                    numerics.rootSecondaryResetAt = parsedInt
                                case (.rootSecondaryWindow, "reset_after_seconds"):
                                    numerics.rootSecondaryResetAfter = parsedInt
                                case (.additionalPrimaryWindow(let entryIndex), "limit_window_seconds"):
                                    numerics.additionalEntries[entryIndex].primaryDuration = parsedInt
                                case (.additionalPrimaryWindow(let entryIndex), "reset_at"):
                                    numerics.additionalEntries[entryIndex].primaryResetAt = parsedInt
                                case (.additionalPrimaryWindow(let entryIndex), "reset_after_seconds"):
                                    numerics.additionalEntries[entryIndex].primaryResetAfter = parsedInt
                                case (.additionalSecondaryWindow(let entryIndex), "limit_window_seconds"):
                                    numerics.additionalEntries[entryIndex].secondaryDuration = parsedInt
                                case (.additionalSecondaryWindow(let entryIndex), "reset_at"):
                                    numerics.additionalEntries[entryIndex].secondaryResetAt = parsedInt
                                case (.additionalSecondaryWindow(let entryIndex), "reset_after_seconds"):
                                    numerics.additionalEntries[entryIndex].secondaryResetAfter = parsedInt
                                default:
                                    break
                                }
                            }
                        }
                    }
                }
            } else {
                index = data.index(after: index)
            }
        }

        return numerics
    }

    static func unescapeJSONString(_ bytes: Data) throws -> String {
        var result = ""
        result.reserveCapacity(bytes.count)
        var i = bytes.startIndex
        let end = bytes.endIndex

        while i < end {
            let b = bytes[i]
            if b == UInt8(ascii: "\\") {
                i = bytes.index(after: i)
                guard i < end else {
                    throw ReadFailure.invalidPayload("Unterminated escape sequence in JSON string")
                }
                let esc = bytes[i]
                switch esc {
                case UInt8(ascii: "\""):
                    result.append("\"")
                    i = bytes.index(after: i)
                case UInt8(ascii: "\\"):
                    result.append("\\")
                    i = bytes.index(after: i)
                case UInt8(ascii: "/"):
                    result.append("/")
                    i = bytes.index(after: i)
                case UInt8(ascii: "b"):
                    result.append("\u{08}")
                    i = bytes.index(after: i)
                case UInt8(ascii: "f"):
                    result.append("\u{0C}")
                    i = bytes.index(after: i)
                case UInt8(ascii: "n"):
                    result.append("\n")
                    i = bytes.index(after: i)
                case UInt8(ascii: "r"):
                    result.append("\r")
                    i = bytes.index(after: i)
                case UInt8(ascii: "t"):
                    result.append("\t")
                    i = bytes.index(after: i)
                case UInt8(ascii: "u"):
                    i = bytes.index(after: i)
                    let hexStart = i
                    var count = 0
                    while count < 4 && i < end {
                        let h = bytes[i]
                        guard (h >= UInt8(ascii: "0") && h <= UInt8(ascii: "9")) ||
                              (h >= UInt8(ascii: "a") && h <= UInt8(ascii: "f")) ||
                              (h >= UInt8(ascii: "A") && h <= UInt8(ascii: "F")) else {
                            throw ReadFailure.invalidPayload("Invalid hex digit in unicode escape")
                        }
                        count += 1
                        i = bytes.index(after: i)
                    }
                    guard count == 4 else {
                        throw ReadFailure.invalidPayload("Incomplete unicode escape in JSON string")
                    }
                    guard let hexStr = String(data: bytes[hexStart..<i], encoding: .utf8),
                          let codePoint = UInt32(hexStr, radix: 16) else {
                        throw ReadFailure.invalidPayload("Malformed unicode escape")
                    }

                    // Check for UTF-16 surrogate pairs
                    if codePoint >= 0xD800 && codePoint <= 0xDBFF {
                        guard i + 6 <= end,
                              bytes[i] == UInt8(ascii: "\\"),
                              bytes[bytes.index(after: i)] == UInt8(ascii: "u") else {
                            throw ReadFailure.invalidPayload("Unpaired high surrogate in unicode escape")
                        }
                        let lowHexStart = bytes.index(i, offsetBy: 2)
                        let lowHexEnd = bytes.index(i, offsetBy: 6)
                        guard let lowHexStr = String(data: bytes[lowHexStart..<lowHexEnd], encoding: .utf8),
                              let lowCodePoint = UInt32(lowHexStr, radix: 16),
                              lowCodePoint >= 0xDC00 && lowCodePoint <= 0xDFFF else {
                            throw ReadFailure.invalidPayload("Invalid low surrogate in unicode escape")
                        }
                        let scalarValue = 0x10000 + ((codePoint - 0xD800) << 10) + (lowCodePoint - 0xDC00)
                        guard let scalar = UnicodeScalar(scalarValue) else {
                            throw ReadFailure.invalidPayload("Invalid unicode scalar from surrogate pair")
                        }
                        result.append(Character(scalar))
                        i = lowHexEnd
                    } else if codePoint >= 0xDC00 && codePoint <= 0xDFFF {
                        throw ReadFailure.invalidPayload("Unpaired low surrogate in unicode escape")
                    } else {
                        guard let scalar = UnicodeScalar(codePoint) else {
                            throw ReadFailure.invalidPayload("Invalid unicode scalar")
                        }
                        result.append(Character(scalar))
                    }
                default:
                    throw ReadFailure.invalidPayload("Invalid escape character in JSON string")
                }
            } else {
                let startNonEsc = i
                while i < end && bytes[i] != UInt8(ascii: "\\") && bytes[i] != UInt8(ascii: "\"") {
                    i = bytes.index(after: i)
                }
                guard let nonEscStr = String(data: bytes[startNonEsc..<i], encoding: .utf8) else {
                    throw ReadFailure.invalidPayload("Invalid UTF-8 sequence in JSON string")
                }
                result.append(nonEscStr)
            }
        }

        return result
    }

    private static func parseExactJSONInteger(tokenBytes: Data, fieldName: String) throws -> Int64 {
        guard !tokenBytes.isEmpty else {
            throw ReadFailure.invalidPayload("Window \(fieldName) has empty numeric token")
        }

        guard let tokenStr = String(data: tokenBytes, encoding: .utf8) else {
            throw ReadFailure.invalidPayload("Window \(fieldName) has invalid token encoding")
        }

        // Non-negative integer required (leading - or + rejected)
        if tokenStr.hasPrefix("-") || tokenStr.hasPrefix("+") {
            throw ReadFailure.invalidPayload("Window \(fieldName) must be a non-negative integer")
        }

        // Split base and exponent
        let eParts = tokenStr.split(whereSeparator: { $0 == "e" || $0 == "E" })
        if eParts.count > 2 || eParts.isEmpty {
            throw ReadFailure.invalidPayload("Window \(fieldName) has malformed numeric exponent")
        }

        let baseStr = String(eParts[0])
        var expVal: Int = 0
        if eParts.count == 2 {
            let expStr = String(eParts[1])
            guard let parsedExp = Int(expStr) else {
                throw ReadFailure.invalidPayload("Window \(fieldName) has invalid exponent value")
            }
            expVal = parsedExp
        }

        // Split integer part and fractional part
        let dotParts = baseStr.split(separator: ".", omittingEmptySubsequences: false)
        if dotParts.count > 2 || dotParts.isEmpty {
            throw ReadFailure.invalidPayload("Window \(fieldName) has malformed decimal point")
        }

        let intDigits = String(dotParts[0])
        guard !intDigits.isEmpty else {
            throw ReadFailure.invalidPayload("Window \(fieldName) missing integer digits")
        }
        for c in intDigits {
            guard c >= "0" && c <= "9" else {
                throw ReadFailure.invalidPayload("Window \(fieldName) contains non-digit characters")
            }
        }

        let fracDigits: String
        if dotParts.count == 2 {
            fracDigits = String(dotParts[1])
            guard !fracDigits.isEmpty else {
                throw ReadFailure.invalidPayload("Window \(fieldName) missing fractional digits after decimal point")
            }
            for c in fracDigits {
                guard c >= "0" && c <= "9" else {
                    throw ReadFailure.invalidPayload("Window \(fieldName) contains non-digit characters")
                }
            }
        } else {
            fracDigits = ""
        }

        let allDigits = Array(intDigits + fracDigits)
        let originalDecimalPos = intDigits.count

        // If all digits are zero, value is mathematically zero regardless of exponent (e.g. 0e100 == 0)
        let isZero = !allDigits.contains(where: { $0 != "0" })
        if isZero {
            return 0
        }

        // Non-zero values with extreme exponents reject as overflow/fraction
        if expVal < -1000 {
            throw ReadFailure.invalidPayload("Window \(fieldName) must be an integer")
        }
        if expVal > 1000 {
            throw ReadFailure.invalidPayload("Window \(fieldName) integer overflow")
        }

        let newDecimalPos = originalDecimalPos + expVal

        // If newDecimalPos <= 0: all digits are to the right of the decimal point
        if newDecimalPos <= 0 {
            throw ReadFailure.invalidPayload("Window \(fieldName) must be an integer")
        }

        // If newDecimalPos < allDigits.count: digits after newDecimalPos are fractional
        if newDecimalPos < allDigits.count {
            let fractionalPart = allDigits[newDecimalPos...]
            if fractionalPart.contains(where: { $0 != "0" }) {
                throw ReadFailure.invalidPayload("Window \(fieldName) must be an integer")
            }
        }

        // Accumulate integer digits with strict overflow detection
        let integerDigits = allDigits[0..<min(newDecimalPos, allDigits.count)]
        var value: Int64 = 0

        for char in integerDigits {
            guard let digit = char.wholeNumberValue else {
                throw ReadFailure.invalidPayload("Window \(fieldName) invalid digit")
            }
            let (mul, mulOverflow) = value.multipliedReportingOverflow(by: 10)
            if mulOverflow {
                throw ReadFailure.invalidPayload("Window \(fieldName) integer overflow")
            }
            let (add, addOverflow) = mul.addingReportingOverflow(Int64(digit))
            if addOverflow {
                throw ReadFailure.invalidPayload("Window \(fieldName) integer overflow")
            }
            value = add
        }

        // If newDecimalPos > allDigits.count, multiply by 10 for each trailing zero
        if newDecimalPos > allDigits.count {
            let trailingZeros = newDecimalPos - allDigits.count
            if trailingZeros > 30 {
                throw ReadFailure.invalidPayload("Window \(fieldName) integer overflow")
            }
            for _ in 0..<trailingZeros {
                let (mul, mulOverflow) = value.multipliedReportingOverflow(by: 10)
                if mulOverflow {
                    throw ReadFailure.invalidPayload("Window \(fieldName) integer overflow")
                }
                value = mul
            }
        }

        return value
    }

    private static func parseWindow(
        dict: [String: Any],
        id: WindowID,
        pool: QuotaPool,
        period: QuotaPeriod,
        label: String,
        expectedDuration: Int,
        windowName: String,
        exactDuration: Int64?,
        exactResetAt: Int64?,
        exactResetAfter: Int64?,
        d1Records: inout [D1Record]
    ) throws -> UsageWindow {
        // Duration validation from exact raw token
        guard let exactDuration = exactDuration else {
            throw ReadFailure.invalidPayload("Window \(windowName) missing limit_window_seconds")
        }
        guard exactDuration == Int64(expectedDuration) else {
            throw ReadFailure.unsupportedPayload("Window \(windowName) duration does not match expected duration")
        }

        // used_percent validation (direct 0-100 scale, boolean rejected, finite numbers accepted)
        guard let usedNum = dict["used_percent"] as? NSNumber,
              CFGetTypeID(usedNum as CFTypeRef) != CFBooleanGetTypeID() else {
            throw ReadFailure.invalidPayload("Window \(windowName) missing or invalid used_percent (boolean rejected)")
        }
        let usedDouble = usedNum.doubleValue
        guard usedDouble.isFinite else {
            throw ReadFailure.invalidPayload("Window \(windowName) used_percent is not finite")
        }
        guard let usedPercentage = try? Percentage(used: usedDouble) else {
            throw ReadFailure.invalidPayload("Window \(windowName) used_percent is out of range 0-100")
        }

        // reset_at validation from exact raw token (must be within exact Double representation range for Date fidelity)
        guard let exactResetAt = exactResetAt else {
            throw ReadFailure.invalidPayload("Window \(windowName) missing reset_at")
        }
        let maxExactIntegerInDouble: Int64 = 9_007_199_254_740_991 // 2^53 - 1
        guard exactResetAt >= 0, exactResetAt <= maxExactIntegerInDouble else {
            throw ReadFailure.invalidPayload("Window \(windowName) reset_at must be an integer timestamp")
        }
        let resetDate = Date(timeIntervalSince1970: Double(exactResetAt))

        // A window nobody has used has not started, so Codex rolls its reset forward on every read: `reset_after_seconds`
        // equals the window's length and `reset_at` is "now + length". Mark's history, 4 Nov to 14 Dec 2026: 2,014
        // unused 5-hour reads and 40 weekly ones, all shown as a fixed reset that never came. Both values are exact
        // integers from one response, so no clock is involved. A started window, even one still reading 0% (Codex
        // sends whole percentages), counts down below its length. A missing key is not evidence, so the window stays
        // fixed. Plan: docs/superpowers/plans/2026-12-14-pace-tick-and-codex-untouched.md, D1.
        let isUnused = usedPercentage == .zero && exactResetAfter == exactDuration

        let window = UsageWindow(
            id: id,
            pool: pool,
            period: period,
            displayLabel: label,
            used: usedPercentage,
            resetsAt: resetDate,
            semantics: isUnused ? .idleRolling : .fixedBoundary,
            length: TimeInterval(exactDuration)
        )
        // Appended here, not at the four call sites, so no window can be left out of the `[CODEX-D1]` line.
        d1Records.append(D1Record(
            windowName: windowName,
            isBase: pool == subscriptionPoolID,
            window: window,
            usedText: usedNum.stringValue,
            exactResetAfter: exactResetAfter,
            jsonResetAfter: dict["reset_after_seconds"] as? NSNumber,
            exactDuration: exactDuration,
            exactResetAt: exactResetAt
        ))
        return window
    }

    static func isJSONBoolean(_ value: Any) -> Bool {
        CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
    }
}
