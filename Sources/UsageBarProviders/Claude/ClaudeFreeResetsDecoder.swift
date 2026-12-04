import Foundation
import UsageBarDomain

/// Decoder for the auxiliary `?cedar_ember=1` Claude usage response body.
///
/// The helper's skip strings and auxiliary details live here because both sides of the
/// helper boundary import `UsageBarProviders`, while `UsageBarRuntime` cannot import
/// `UsageBarClaudeDesktopHelperSupport`.
public enum ClaudeFreeResetsDecoder {
    public static let maxResets = 20

    // Decoder details
    public static let invalidJSONDuplicateKeyDetail = "Invalid JSON: duplicate key"
    public static let invalidJSONKeyDetail = "Invalid JSON key"
    public static let invalidJSONDetail = "Invalid JSON"
    public static let invalidCedarEmberMissingDetail = "Invalid cedar_ember: missing"
    public static let invalidCedarEmberNotAnObjectDetail = "Invalid cedar_ember: not an object"
    public static let invalidCedarEmberEligibleDetail = "Invalid cedar_ember eligible"
    public static let notEligibleDetail = "Not eligible"
    public static let invalidCedarEmberGrantsDetail = "Invalid cedar_ember grants"
    public static let invalidGrantDetail = "Invalid grant"
    public static let invalidGrantPausedDetail = "Invalid grant paused"
    public static let invalidGrantResetsLeftDetail = "Invalid grant resets_left"
    public static let invalidGrantStartsAtDetail = "Invalid grant starts_at"
    public static let invalidGrantEndsAtDetail = "Invalid grant ends_at"
    public static let invalidGrantTypeDetail = "Invalid grant type"
    public static let unsupportedGrantTypeDetail = "Unsupported grant type"
    public static let unsupportedResetCountDetail = "Unsupported reset count"

    // Helper skip and auxiliary details
    public static let skippedNoWindowDetail = "Skipped: no five-hour window open"
    public static let skippedWindowAlreadyClosedDetail = "Skipped: five-hour window already closed"
    public static let skippedWindowClosesWithinMinuteDetail = "Skipped: five-hour window closes within a minute"
    public static let skippedCollectionTimeShortDetail = "Skipped: collection time ran short"
    public static let requestRouteRejectedDetail = "Request route rejected"
    public static let responseNotHTTPDetail = "Response is not HTTP"
    public static let invalidJSONTooDeepDetail = "Invalid JSON: too deep"
    public static let unexpectedErrorDetail = "Unexpected error"

    public static let fixedDetails: Set<String> = [
        invalidJSONDuplicateKeyDetail,
        invalidJSONKeyDetail,
        invalidJSONDetail,
        invalidCedarEmberMissingDetail,
        invalidCedarEmberNotAnObjectDetail,
        invalidCedarEmberEligibleDetail,
        notEligibleDetail,
        invalidCedarEmberGrantsDetail,
        invalidGrantDetail,
        invalidGrantPausedDetail,
        invalidGrantResetsLeftDetail,
        invalidGrantStartsAtDetail,
        invalidGrantEndsAtDetail,
        invalidGrantTypeDetail,
        unsupportedGrantTypeDetail,
        unsupportedResetCountDetail,
        skippedNoWindowDetail,
        skippedWindowAlreadyClosedDetail,
        skippedWindowClosesWithinMinuteDetail,
        skippedCollectionTimeShortDetail,
        requestRouteRejectedDetail,
        responseNotHTTPDetail,
        invalidJSONTooDeepDetail,
        unexpectedErrorDetail
    ]

    public static func decode(_ data: Data, now: Date) -> FreeResets {
        do {
            // Reused, not copied, so both reset decoders reject duplicates the same way.
            try CodexResetCreditsDecoder.validateDuplicateKeysAndStructure(data)
        } catch let ReadFailure.invalidPayload(detail) {
            return .unreadable(detail)
        } catch {
            return .unreadable(invalidJSONDetail)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .unreadable(invalidJSONDetail)
        }

        guard let rawCedarEmber = json["cedar_ember"] else {
            return .unreadable(invalidCedarEmberMissingDetail)
        }
        if rawCedarEmber is NSNull {
            return .unreadable(invalidCedarEmberMissingDetail)
        }
        guard let cedarEmber = rawCedarEmber as? [String: Any] else {
            return .unreadable(invalidCedarEmberNotAnObjectDetail)
        }

        guard let eligibleNum = cedarEmber["eligible"] as? NSNumber,
              CFGetTypeID(eligibleNum as CFTypeRef) == CFBooleanGetTypeID() else {
            return .unreadable(invalidCedarEmberEligibleDetail)
        }
        // Not "None": the server answered OAuth `eligible: false` with reason "surface" on 8 Oct while Mark held a
        // reset, so false may mean this request was refused, not that no reset exists (plan Design 10).
        guard eligibleNum.boolValue else {
            return .unreadable(notEligibleDetail)
        }

        guard let grants = cedarEmber["grants"] as? [Any] else {
            return .unreadable(invalidCedarEmberGrantsDetail)
        }

        var expiries: [Date] = []

        for grantItem in grants {
            guard let grant = grantItem as? [String: Any] else {
                return .unreadable(invalidGrantDetail)
            }

            guard let pausedNum = grant["paused"] as? NSNumber,
                  CFGetTypeID(pausedNum as CFTypeRef) == CFBooleanGetTypeID() else {
                return .unreadable(invalidGrantPausedDetail)
            }
            if pausedNum.boolValue {
                continue
            }

            guard let resetsLeftNum = grant["resets_left"] as? NSNumber,
                  CFGetTypeID(resetsLeftNum as CFTypeRef) != CFBooleanGetTypeID() else {
                return .unreadable(invalidGrantResetsLeftDetail)
            }
            let resetsLeftDouble = resetsLeftNum.doubleValue
            guard resetsLeftDouble.isFinite,
                  resetsLeftDouble >= 0,
                  resetsLeftDouble.rounded(.towardZero) == resetsLeftDouble else {
                return .unreadable(invalidGrantResetsLeftDetail)
            }
            if resetsLeftDouble == 0 {
                continue
            }

            guard let startsAtStr = grant["starts_at"] as? String,
                  let startsAt = ClaudeUsageDecoder.parseTimestamp(startsAtStr) else {
                return .unreadable(invalidGrantStartsAtDetail)
            }
            if startsAt > now {
                continue
            }

            guard let endsAtStr = grant["ends_at"] as? String,
                  let endsAt = ClaudeUsageDecoder.parseTimestamp(endsAtStr) else {
                return .unreadable(invalidGrantEndsAtDetail)
            }

            guard let grantType = grant["type"] as? String else {
                return .unreadable(invalidGrantTypeDetail)
            }
            // The Claude app also lists a "5-hour reset" kind, whose spelling here has not been observed. Counting
            // every type would merge two kinds Mark sees apart, so any other type rejects the block (plan Design 6).
            guard grantType == "full" else {
                return .unreadable(unsupportedGrantTypeDetail)
            }

            if Double(expiries.count) + resetsLeftDouble > Double(maxResets) {
                return .unreadable(unsupportedResetCountDetail)
            }
            let count = Int(resetsLeftDouble)
            for _ in 0..<count {
                expiries.append(endsAt)
            }
        }

        return .available(expiries: expiries)
    }
}
