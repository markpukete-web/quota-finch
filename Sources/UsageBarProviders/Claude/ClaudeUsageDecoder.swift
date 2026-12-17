import CryptoKit
import Foundation
import UsageBarDomain

public enum ClaudeUsageDecoder {
    public static let limitsInvalidDetail = "claude_limits_invalid"
    public static let scopedLimitInvalidDetail = "claude_scoped_limit_invalid"
    public static let scopedLimitCountDetail = "claude_scoped_limit_count"
    public static let cloudCreditInvalidDetail = "claude_cloud_credit_invalid"
    public static let duplicateKeyDetail = "claude_usage_duplicate_key"
    public static let numberTooLongDetail = "claude_usage_number_too_long"
    public static let extraUsageInvalidObjectDetail = "claude_extra_usage_invalid_object"
    public static let extraUsageInvalidEnabledDetail = "claude_extra_usage_invalid_enabled"
    public static let extraUsageInvalidCurrencyDetail = "claude_extra_usage_invalid_currency"
    public static let extraUsageInvalidScaleDetail = "claude_extra_usage_invalid_scale"
    public static let extraUsageInvalidLimitDetail = "claude_extra_usage_invalid_limit"
    public static let extraUsageInvalidUsedDetail = "claude_extra_usage_invalid_used"

    public static let extraUsageInvalidDetails: Set<String> = [
        extraUsageInvalidObjectDetail,
        extraUsageInvalidEnabledDetail,
        extraUsageInvalidCurrencyDetail,
        extraUsageInvalidScaleDetail,
        extraUsageInvalidLimitDetail,
        extraUsageInvalidUsedDetail
    ]
    public static let maxScopedPoolNameBytes = 128

    public static let fiveHourWindowID = try! WindowID(validating: "claude.five-hour")
    private static let sevenDayWindowID = try! WindowID(validating: "claude.seven-day")
    static let subscriptionPoolID = try! QuotaPool(validating: "claude.subscription")

    public static func decode(_ data: Data) throws -> ProviderReading {
        // JSONSerialization keeps one of two equal keys with no error: "is_enabled":false,"is_enabled":true reads as
        // true (Sol, 13 Oct). So the bytes are scanned first, with the scanner the reset decoders already share.
        do {
            try CodexResetCreditsDecoder.validateDuplicateKeysAndStructure(data)
        } catch let ReadFailure.invalidPayload(detail) where detail == ClaudeFreeResetsDecoder.invalidJSONDuplicateKeyDetail {
            throw ReadFailure.invalidPayload(duplicateKeyDetail)
        } catch {
            throw ReadFailure.invalidPayload("Claude usage payload is not a valid JSON dictionary")
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReadFailure.invalidPayload("Claude usage payload is not a valid JSON dictionary")
        }

        var windows: [UsageWindow] = []

        if let fiveHour = try extractWindow(
            from: json,
            key: "five_hour",
            id: fiveHourWindowID
        ) {
            windows.append(fiveHour)
        }

        if let sevenDay = try extractWindow(
            from: json,
            key: "seven_day",
            id: sevenDayWindowID
        ) {
            windows.append(sevenDay)
        }

        guard !windows.isEmpty else {
            throw ReadFailure.invalidPayload("Neither five_hour nor seven_day window was found in payload")
        }

        // Limits handling from 24 Sep Desktop capture:
        // The Desktop capture carries root "limits" as an array of objects:
        // - session entry (kind: "session", group: "session", scope: null, percent: 2)
        // - weekly_all entry (kind: "weekly_all", group: "weekly", scope: null, percent: 33)
        // - weekly_scoped entry (kind: "weekly_scoped", group: "weekly", percent: 31,
        //   resets_at: ISO 8601 timestamp, scope.model.display_name: "Fable", scope.model.id: null)
        // Every entry also carries is_active and an unnamed 8-character string key; scope carries
        // an unnamed 7-character null key. Unknown keys on recognized entries are permitted because
        // live captures contain provider-internal / future keys; rejecting them would fail the whole
        // Claude reading on the first live response.
        // A single Swift Character does not bound serialized byte count (e.g. "F" + 700 acute accents
        // is 1 Character but 1,401 bytes), so scoped pool display names are capped at 128 UTF-8 bytes.
        // This cap is Claude-only because only Claude usage payloads traverse the helper stdout pipe (4,096 bytes).
        var scopedWindows: [UsageWindow] = []
        var scopedPools: [QuotaPoolInfo] = []
        var seenPoolIDs = Set<QuotaPool>()

        if let rawLimits = json["limits"] {
            if !(rawLimits is NSNull) {
                guard let limitsArray = rawLimits as? [Any] else {
                    throw ReadFailure.invalidPayload(limitsInvalidDetail)
                }

                for element in limitsArray {
                    guard let dict = element as? [String: Any] else {
                        throw ReadFailure.invalidPayload(limitsInvalidDetail)
                    }

                    guard let kind = dict["kind"] as? String,
                          let group = dict["group"] as? String,
                          kind == "weekly_scoped",
                          group == "weekly" else {
                        continue
                    }

                    // 1. resets_at check: missing or null skips the element immediately
                    guard let rawResetsAt = dict["resets_at"], !(rawResetsAt is NSNull) else {
                        continue
                    }
                    guard let resetsAtStr = rawResetsAt as? String,
                          let resetsAt = parseTimestamp(resetsAtStr) else {
                        throw ReadFailure.invalidPayload(scopedLimitInvalidDetail)
                    }

                    // 2. scope check: scope.model.display_name must be non-empty after sanitizeDisplayString;
                    // model.id must be absent, null, or non-empty string after trimming whitespace.
                    guard let scopeDict = dict["scope"] as? [String: Any],
                          let modelDict = scopeDict["model"] as? [String: Any],
                          let rawDisplayName = modelDict["display_name"] as? String else {
                        throw ReadFailure.invalidPayload(scopedLimitInvalidDetail)
                    }
                    let sanitizedDisplayName = sanitizeDisplayString(rawDisplayName)
                    guard !sanitizedDisplayName.isEmpty else {
                        throw ReadFailure.invalidPayload(scopedLimitInvalidDetail)
                    }

                    var trimmedModelID: String? = nil
                    if let rawID = modelDict["id"], !(rawID is NSNull) {
                        guard let idStr = rawID as? String else {
                            throw ReadFailure.invalidPayload(scopedLimitInvalidDetail)
                        }
                        let trimmed = idStr.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else {
                            throw ReadFailure.invalidPayload(scopedLimitInvalidDetail)
                        }
                        trimmedModelID = trimmed
                    }

                    // 3. All-models scope check (CodexBar rule): skip the element
                    let displayNameSlug = slug(sanitizedDisplayName)
                    if displayNameSlug == "all-models" {
                        continue
                    }
                    if let trimmedID = trimmedModelID {
                        let idSlug = slug(trimmedID)
                        if idSlug == "all-models" || idSlug.hasSuffix("-all-models") {
                            continue
                        }
                    }

                    // 4. percent check: must be NSNumber (not boolean) with valid Percentage(used:)
                    guard let rawPercent = dict["percent"] as? NSNumber,
                          CFGetTypeID(rawPercent as CFTypeRef) != CFBooleanGetTypeID() else {
                        throw ReadFailure.invalidPayload(scopedLimitInvalidDetail)
                    }
                    guard let percentage = try? Percentage(used: rawPercent.doubleValue) else {
                        throw ReadFailure.invalidPayload(scopedLimitInvalidDetail)
                    }

                    // 5. Identity and pool ID generation:
                    // Identity is trimmed model.id when present, else sanitized display name before byte cap.
                    let identity = trimmedModelID ?? sanitizedDisplayName
                    let digest = SHA256.hash(data: Data(identity.utf8))
                    let hexStr = digest.map { String(format: "%02x", $0) }.joined()
                    let hash40 = String(hexStr.prefix(40))
                    let poolIDStr = "claude.scoped." + hash40
                    guard let poolID = try? QuotaPool(validating: poolIDStr) else {
                        throw ReadFailure.invalidPayload(scopedLimitInvalidDetail)
                    }
                    guard !seenPoolIDs.contains(poolID) else {
                        throw ReadFailure.invalidPayload(scopedLimitInvalidDetail)
                    }
                    seenPoolIDs.insert(poolID)

                    // Pool display name: UTF-8 128-byte cap.
                    // Drop whole Characters from the end until prefix fits within limit minus ellipsis bytes.
                    var poolDisplayName = sanitizedDisplayName
                    if poolDisplayName.utf8.count > maxScopedPoolNameBytes {
                        let maxPrefixBytes = maxScopedPoolNameBytes - "…".utf8.count
                        while poolDisplayName.utf8.count > maxPrefixBytes {
                            poolDisplayName.removeLast()
                        }
                        poolDisplayName.append("…")
                    }

                    // 6. Make scoped window
                    let windowIDStr = poolIDStr + ".weekly"
                    let window = try makeScopedWindow(id: windowIDStr, used: percentage, resetsAt: resetsAt)
                    scopedWindows.append(window)
                    scopedPools.append(QuotaPoolInfo(pool: poolID, displayName: poolDisplayName))
                }
            }
        }

        // Max 4 scoped windows
        guard scopedWindows.count <= 4 else {
            throw ReadFailure.unsupportedPayload(scopedLimitCountDetail)
        }

        windows.append(contentsOf: scopedWindows)
        let pools = [subscriptionPool] + scopedPools
        let cloudCredit = try decodeCloudCredit(json)
        let monthlySpend = try decodeMonthlySpend(from: json, rawData: data)

        return ProviderReading(
            windows: windows,
            pools: pools,
            cloudCredit: cloudCredit,
            monthlySpend: monthlySpend
        )
    }

    private struct ExactSpendRoot: Decodable {
        let extra_usage: ExactSpend?
    }

    private struct ExactSpend: Decodable {
        let used_credits: Decimal?
        let monthly_limit: Decimal?
        let decimal_places: Decimal?
    }

    private static func decodeMonthlySpend(from json: [String: Any], rawData: Data) throws -> MonthlySpend? {
        guard let rawExtraUsage = json["extra_usage"] else { return nil }
        if rawExtraUsage is NSNull { return nil }
        guard let extraUsage = rawExtraUsage as? [String: Any] else {
            throw ReadFailure.invalidPayload(extraUsageInvalidObjectDetail)
        }

        guard let rawEnabled = extraUsage["is_enabled"],
              CFGetTypeID(rawEnabled as CFTypeRef) == CFBooleanGetTypeID(),
              let isEnabled = rawEnabled as? Bool else {
            throw ReadFailure.invalidPayload(extraUsageInvalidEnabledDetail)
        }

        if !isEnabled {
            return .off
        }

        // Length is checked only in a block that is switched on. A switched-off block reads as `.off` without these
        // fields, so a long number in one of them must not withdraw the reading (Codex P2 on PR #14, third finding).
        // The scan in `decode` has already passed these bytes for duplicate keys and structure.
        do {
            try CodexResetCreditsDecoder.validateDuplicateKeysAndStructure(rawData, exactNumberPaths: [
                ["extra_usage", "used_credits"], ["extra_usage", "monthly_limit"], ["extra_usage", "decimal_places"]
            ])
        } catch let ReadFailure.invalidPayload(detail) where detail == ClaudePurchasedCreditDecoder.invalidJSONNumberTooLongDetail {
            throw ReadFailure.invalidPayload(numberTooLongDetail)
        }

        guard let currency = extraUsage["currency"] as? String,
              currency.count == 3,
              currency.allSatisfy({ $0.isASCII && $0.isUppercase }) else {
            throw ReadFailure.invalidPayload(extraUsageInvalidCurrencyDetail)
        }

        guard let rawScale = extraUsage["decimal_places"],
              CFGetTypeID(rawScale as CFTypeRef) != CFBooleanGetTypeID(),
              rawScale is NSNumber else {
            throw ReadFailure.invalidPayload(extraUsageInvalidScaleDetail)
        }

        guard let rawLimit = extraUsage["monthly_limit"],
              CFGetTypeID(rawLimit as CFTypeRef) != CFBooleanGetTypeID(),
              rawLimit is NSNumber else {
            throw ReadFailure.invalidPayload(extraUsageInvalidLimitDetail)
        }

        guard let rawUsed = extraUsage["used_credits"],
              CFGetTypeID(rawUsed as CFTypeRef) != CFBooleanGetTypeID(),
              rawUsed is NSNumber else {
            throw ReadFailure.invalidPayload(extraUsageInvalidUsedDetail)
        }

        // The walk above checks presence and JSON type only. The values come from a second decode of the same bytes:
        // JSONSerialization turns a token such as 847.00000000000001 into the double 847, so a ceiling taken from its
        // decimalValue is 847 where the token says 848, while JSONDecoder builds a Decimal from the token's digits
        // (measured 13 Oct on another figure, scratch/claude-prepaid-credits-2026-10-12/spend-ceiling-probe-2.log and
        // spend-exact-decode-probe.log; the same holds for 847, checked 1 Dec 2026).
        let exactSpend: ExactSpend
        do {
            let exactRoot = try JSONDecoder().decode(ExactSpendRoot.self, from: rawData)
            guard let spend = exactRoot.extra_usage else {
                throw ReadFailure.invalidPayload(extraUsageInvalidObjectDetail)
            }
            exactSpend = spend
        } catch let error as DecodingError {
            switch error {
            case .typeMismatch(_, let context),
                 .valueNotFound(_, let context),
                 .dataCorrupted(let context):
                if let lastKey = context.codingPath.last?.stringValue {
                    switch lastKey {
                    case "used_credits": throw ReadFailure.invalidPayload(extraUsageInvalidUsedDetail)
                    case "monthly_limit": throw ReadFailure.invalidPayload(extraUsageInvalidLimitDetail)
                    case "decimal_places": throw ReadFailure.invalidPayload(extraUsageInvalidScaleDetail)
                    default: throw ReadFailure.invalidPayload(extraUsageInvalidObjectDetail)
                    }
                }
                throw ReadFailure.invalidPayload(extraUsageInvalidObjectDetail)
            default:
                // Every field is optional, so a missing key decodes as nil and is caught below, not here.
                throw ReadFailure.invalidPayload(extraUsageInvalidObjectDetail)
            }
        } catch {
            throw ReadFailure.invalidPayload(extraUsageInvalidObjectDetail)
        }

        guard var scaleDec = exactSpend.decimal_places, scaleDec.isFinite else {
            throw ReadFailure.invalidPayload(extraUsageInvalidScaleDetail)
        }
        var roundedScale = Decimal()
        NSDecimalRound(&roundedScale, &scaleDec, 0, .plain)
        guard roundedScale == scaleDec, scaleDec >= 0, scaleDec <= 4 else {
            throw ReadFailure.invalidPayload(extraUsageInvalidScaleDetail)
        }
        let decimalPlaces = NSDecimalNumber(decimal: scaleDec).intValue

        guard var limitDec = exactSpend.monthly_limit, limitDec.isFinite else {
            throw ReadFailure.invalidPayload(extraUsageInvalidLimitDetail)
        }
        var roundedLimit = Decimal()
        NSDecimalRound(&roundedLimit, &limitDec, 0, .plain)
        guard roundedLimit == limitDec, limitDec >= 0, limitDec <= 1_000_000_000 else {
            throw ReadFailure.invalidPayload(extraUsageInvalidLimitDetail)
        }
        let limitMinorUnits = NSDecimalNumber(decimal: limitDec).intValue

        guard var usedDec = exactSpend.used_credits, usedDec.isFinite,
              usedDec >= 0, usedDec <= 1_000_000_000 else {
            throw ReadFailure.invalidPayload(extraUsageInvalidUsedDetail)
        }
        var roundedUsed = Decimal()
        NSDecimalRound(&roundedUsed, &usedDec, 0, .up)
        guard roundedUsed >= 0, roundedUsed <= 1_000_000_000 else {
            throw ReadFailure.invalidPayload(extraUsageInvalidUsedDetail)
        }
        let usedMinorUnits = NSDecimalNumber(decimal: roundedUsed).intValue

        return .on(
            usedMinorUnits: usedMinorUnits,
            limitMinorUnits: limitMinorUnits,
            decimalPlaces: decimalPlaces,
            currency: currency
        )
    }

    private static func decodeCloudCredit(_ json: [String: Any]) throws -> CloudCredit {
        guard let rawCredit = json["iguana_necktie"] else {
            return .notGranted
        }
        if rawCredit is NSNull {
            return .notGranted
        }
        guard let dict = rawCredit as? [String: Any] else {
            throw ReadFailure.invalidPayload(cloudCreditInvalidDetail)
        }

        guard let limitNum = dict["limit_dollars"] as? NSNumber,
              CFGetTypeID(limitNum as CFTypeRef) != CFBooleanGetTypeID() else {
            throw ReadFailure.invalidPayload(cloudCreditInvalidDetail)
        }
        let limit = limitNum.doubleValue

        guard let remainingNum = dict["remaining_dollars"] as? NSNumber,
              CFGetTypeID(remainingNum as CFTypeRef) != CFBooleanGetTypeID() else {
            throw ReadFailure.invalidPayload(cloudCreditInvalidDetail)
        }
        let remaining = remainingNum.doubleValue

        guard let resetsAtStr = dict["resets_at"] as? String,
              let resetsAt = parseTimestamp(resetsAtStr) else {
            throw ReadFailure.invalidPayload(cloudCreditInvalidDetail)
        }

        guard let rawLocked = dict["locked_reason"] else {
            throw ReadFailure.invalidPayload(cloudCreditInvalidDetail)
        }
        let locked: Bool
        if rawLocked is NSNull {
            locked = false
        } else if rawLocked is String {
            locked = true
        } else {
            throw ReadFailure.invalidPayload(cloudCreditInvalidDetail)
        }

        let credit = CloudCredit.granted(
            limitDollars: limit,
            remainingDollars: remaining,
            expiresAt: resetsAt,
            locked: locked
        )
        guard credit.isValid else {
            throw ReadFailure.invalidPayload(cloudCreditInvalidDetail)
        }
        return credit
    }

    private static func slug(_ input: String) -> String {
        let lower = input.lowercased()
        var result = ""
        var inSeparatorRun = false
        for scalar in lower.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                result.append(Character(scalar))
                inSeparatorRun = false
            } else {
                if !inSeparatorRun {
                    result.append("-")
                    inSeparatorRun = true
                }
            }
        }
        return result.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    private static func extractWindow(
        from json: [String: Any],
        key: String,
        id: WindowID
    ) throws -> UsageWindow? {
        guard let raw = json[key] else {
            return nil
        }
        if raw is NSNull {
            return nil
        }
        guard let dict = raw as? [String: Any] else {
            throw ReadFailure.invalidPayload("\(key) is not a JSON object")
        }
        return try parseWindow(
            dict: dict,
            id: id
        )
    }

    private static func parseWindow(
        dict: [String: Any],
        id: WindowID
    ) throws -> UsageWindow? {
        guard let rawResetsAt = dict["resets_at"] else {
            return nil
        }
        if rawResetsAt is NSNull {
            return nil
        }

        guard let resetsAtStr = rawResetsAt as? String,
              let resetsAt = parseTimestamp(resetsAtStr) else {
            throw ReadFailure.invalidPayload("Window \(id.rawValue) missing or unparseable resets_at timestamp")
        }

        guard let utilizationNum = dict["utilization"] as? NSNumber,
              CFGetTypeID(utilizationNum as CFTypeRef) != CFBooleanGetTypeID() else {
            throw ReadFailure.invalidPayload("Window \(id.rawValue) missing or invalid utilization (boolean rejected)")
        }
        let utilization = utilizationNum.doubleValue

        guard let percentage = try? Percentage(used: utilization) else {
            throw ReadFailure.invalidPayload("Window \(id.rawValue) utilization \(utilization) out of range or not finite")
        }

        return try makeWindow(
            id: id.rawValue,
            used: percentage,
            resetsAt: resetsAt
        )
    }

    public static func parseTimestamp(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

    // Claude sends no window length. Its window names carry it: `five_hour` and `seven_day`, and every scoped window
    // is weekly. Used only for the popover's pace tick (plan 2026-12-14-pace-tick-and-codex-untouched.md, D3).
    static let fiveHourLength: TimeInterval = 5 * 60 * 60
    static let sevenDayLength: TimeInterval = 7 * 24 * 60 * 60

    public static func makeWindow(id: String, used: Percentage, resetsAt: Date) throws -> UsageWindow {
        if id == fiveHourWindowID.rawValue {
            return UsageWindow(
                id: fiveHourWindowID,
                pool: subscriptionPoolID,
                period: .session,
                displayLabel: "5h",
                used: used,
                resetsAt: resetsAt,
                length: fiveHourLength
            )
        } else if id == sevenDayWindowID.rawValue {
            return UsageWindow(
                id: sevenDayWindowID,
                pool: subscriptionPoolID,
                period: .weekly,
                displayLabel: "7d",
                used: used,
                resetsAt: resetsAt,
                length: sevenDayLength
            )
        } else {
            throw ReadFailure.unsupportedPayload("Unknown Claude window ID")
        }
    }

    public static func isCoreWindowID(_ id: String) -> Bool {
        id == fiveHourWindowID.rawValue || id == sevenDayWindowID.rawValue
    }

    public static func isScopedWindowID(_ id: String) -> Bool {
        guard id.hasPrefix("claude.scoped."), id.hasSuffix(".weekly") else {
            return false
        }
        let prefixCount = "claude.scoped.".count
        let suffixCount = ".weekly".count
        guard id.count == prefixCount + 40 + suffixCount else {
            return false
        }
        let hexStart = id.index(id.startIndex, offsetBy: prefixCount)
        let hexEnd = id.index(id.endIndex, offsetBy: -suffixCount)
        let hexPart = id[hexStart..<hexEnd]
        for scalar in hexPart.unicodeScalars {
            guard (scalar.value >= 0x30 && scalar.value <= 0x39) || (scalar.value >= 0x61 && scalar.value <= 0x66) else {
                return false
            }
        }
        return true
    }

    public static func makeScopedWindow(id: String, used: Percentage, resetsAt: Date) throws -> UsageWindow {
        guard isScopedWindowID(id) else {
            throw ReadFailure.unsupportedPayload("Unknown Claude window ID")
        }
        let poolIDStr = String(id.dropLast(".weekly".count))
        guard let poolID = try? QuotaPool(validating: poolIDStr),
              let winID = try? WindowID(validating: id) else {
            throw ReadFailure.unsupportedPayload("Unknown Claude window ID")
        }
        return UsageWindow(
            id: winID,
            pool: poolID,
            period: .weekly,
            displayLabel: "7d",
            used: used,
            resetsAt: resetsAt,
            length: sevenDayLength
        )
    }

    public static var subscriptionPool: QuotaPoolInfo {
        QuotaPoolInfo(pool: subscriptionPoolID, displayName: "Claude subscription")
    }
}

