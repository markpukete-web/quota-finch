import Foundation
import UsageBarDomain

/// Decoder for the auxiliary Claude purchased prepaid credit response body
/// (`GET /api/organizations/<org>/prepaid/credits`).
///
/// The helper's skip strings and auxiliary details live in `ClaudeFreeResetsDecoder`
/// because both sides of the helper boundary import `UsageBarProviders`, while
/// `UsageBarRuntime` cannot import `UsageBarClaudeDesktopHelperSupport`.
public enum ClaudePurchasedCreditDecoder {
    // The scanner's three details, by reference: a copy that drifted from the scanner's text would make the IPC refuse
    // the helper's line and lose that read's numbers.
    public static let invalidJSONDetail = ClaudeFreeResetsDecoder.invalidJSONDetail
    public static let invalidJSONDuplicateKeyDetail = ClaudeFreeResetsDecoder.invalidJSONDuplicateKeyDetail
    public static let invalidJSONKeyDetail = ClaudeFreeResetsDecoder.invalidJSONKeyDetail
    public static let invalidJSONNumberTooLongDetail = "Invalid JSON: number too long"
    public static let invalidBalanceDetail = "Invalid balance"
    public static let invalidBalanceMoneyDetail = "Invalid balance money"
    public static let invalidBalanceAmountDetail = "Invalid balance amount"
    public static let invalidBalanceExponentDetail = "Invalid balance exponent"
    public static let invalidBalanceCurrencyDetail = "Invalid balance currency"

    public static let fixedDetails: Set<String> = [
        invalidJSONDetail,
        invalidJSONDuplicateKeyDetail,
        invalidJSONKeyDetail,
        invalidJSONNumberTooLongDetail,
        invalidBalanceDetail,
        invalidBalanceMoneyDetail,
        invalidBalanceAmountDetail,
        invalidBalanceExponentDetail,
        invalidBalanceCurrencyDetail,
        ClaudeFreeResetsDecoder.skippedNoWindowDetail,
        ClaudeFreeResetsDecoder.skippedWindowAlreadyClosedDetail,
        ClaudeFreeResetsDecoder.skippedWindowClosesWithinMinuteDetail,
        ClaudeFreeResetsDecoder.skippedCollectionTimeShortDetail,
        ClaudeFreeResetsDecoder.requestRouteRejectedDetail,
        ClaudeFreeResetsDecoder.responseNotHTTPDetail,
        ClaudeFreeResetsDecoder.invalidJSONTooDeepDetail,
        ClaudeFreeResetsDecoder.unexpectedErrorDetail
    ]

    private struct ExactBalanceRoot: Decodable {
        struct Balance: Decodable {
            struct Money: Decodable {
                let amount_minor: Decimal?
                let exponent: Decimal?
            }
            let money: Money?
        }
        let balance: Balance?
    }

    public static func decode(_ data: Data) -> PurchasedCredit {
        do {
            try CodexResetCreditsDecoder.validateDuplicateKeysAndStructure(data, exactNumberPaths: [
                ["balance", "money", "amount_minor"], ["balance", "money", "exponent"]
            ])
        } catch let ReadFailure.invalidPayload(detail) {
            return .unreadable(detail)
        } catch {
            return .unreadable(invalidJSONDetail)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .unreadable(invalidJSONDetail)
        }

        guard let balance = json["balance"] as? [String: Any] else {
            return .unreadable(invalidBalanceDetail)
        }

        guard let money = balance["money"] as? [String: Any] else {
            return .unreadable(invalidBalanceMoneyDetail)
        }

        guard let rawAmount = money["amount_minor"],
              CFGetTypeID(rawAmount as CFTypeRef) != CFBooleanGetTypeID(),
              rawAmount is NSNumber else {
            return .unreadable(invalidBalanceAmountDetail)
        }

        guard let rawExp = money["exponent"],
              CFGetTypeID(rawExp as CFTypeRef) != CFBooleanGetTypeID(),
              rawExp is NSNumber else {
            return .unreadable(invalidBalanceExponentDetail)
        }

        guard let currency = money["currency"] as? String,
              currency.count == 3,
              currency.allSatisfy({ $0.isASCII && $0.isUppercase }) else {
            return .unreadable(invalidBalanceCurrencyDetail)
        }

        // The checks above use the JSONSerialization object for presence and type only. The values come from the token's
        // digits through JSONDecoder, because JSONSerialization can hand back a rounded double (as for the monthly spend,
        // ClaudeUsageDecoder.decodeMonthlySpend).
        let exactMoney: ExactBalanceRoot.Balance.Money
        do {
            let root = try JSONDecoder().decode(ExactBalanceRoot.self, from: data)
            guard let m = root.balance?.money else {
                return .unreadable(invalidBalanceMoneyDetail)
            }
            exactMoney = m
        } catch let error as DecodingError {
            switch error {
            case .typeMismatch(_, let context),
                 .valueNotFound(_, let context),
                 .dataCorrupted(let context):
                if let lastKey = context.codingPath.last?.stringValue {
                    switch lastKey {
                    case "amount_minor": return .unreadable(invalidBalanceAmountDetail)
                    case "exponent": return .unreadable(invalidBalanceExponentDetail)
                    default: return .unreadable(invalidBalanceDetail)
                    }
                }
                return .unreadable(invalidBalanceDetail)
            default:
                // Every field is optional, so a missing key decodes as nil and is caught below, not here.
                return .unreadable(invalidBalanceDetail)
            }
        } catch {
            return .unreadable(invalidBalanceDetail)
        }

        guard var amountDec = exactMoney.amount_minor, amountDec.isFinite else {
            return .unreadable(invalidBalanceAmountDetail)
        }
        var roundedAmount = Decimal()
        NSDecimalRound(&roundedAmount, &amountDec, 0, .plain)
        guard roundedAmount == amountDec, amountDec >= 0, amountDec <= 1_000_000_000 else {
            return .unreadable(invalidBalanceAmountDetail)
        }
        let minorUnits = NSDecimalNumber(decimal: amountDec).intValue

        guard var expDec = exactMoney.exponent, expDec.isFinite else {
            return .unreadable(invalidBalanceExponentDetail)
        }
        var roundedExp = Decimal()
        NSDecimalRound(&roundedExp, &expDec, 0, .plain)
        guard roundedExp == expDec, expDec >= 0, expDec <= 4 else {
            return .unreadable(invalidBalanceExponentDetail)
        }
        let exponent = NSDecimalNumber(decimal: expDec).intValue

        return .balance(minorUnits: minorUnits, exponent: exponent, currency: currency)
    }
}
