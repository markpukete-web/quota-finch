import Foundation
import UsageBarDomain

public enum CodexResetCreditsDecoder {
    private enum JSONContainer {
        case object(keys: Set<String>)
        case array
    }

    /// `exactNumberPaths` names the key paths whose numbers the caller decodes as `Decimal`. Only those are checked for
    /// length, because a long number in a field nobody reads must not withdraw the reading (Codex P2 on PR #14).
    public static func validateDuplicateKeysAndStructure(_ data: Data, exactNumberPaths: Set<[String]> = []) throws {
        var containers: [JSONContainer] = []
        // The key path of each open container, and the key whose value comes next. An array element's step is "[]".
        var paths: [[String]] = []
        var pendingKey: String?
        var index = data.startIndex
        let end = data.endIndex

        while index < end {
            let byte = data[index]
            if byte == UInt8(ascii: "{") {
                paths.append(paths.last.map { $0 + [pendingKey ?? "[]"] } ?? [])
                pendingKey = nil
                containers.append(.object(keys: []))
                index = data.index(after: index)
            } else if byte == UInt8(ascii: "}") {
                guard case .object? = containers.popLast() else {
                    throw ReadFailure.invalidPayload("Invalid JSON")
                }
                paths.removeLast()
                pendingKey = nil
                index = data.index(after: index)
            } else if byte == UInt8(ascii: "[") {
                paths.append(paths.last.map { $0 + [pendingKey ?? "[]"] } ?? [])
                pendingKey = nil
                containers.append(.array)
                index = data.index(after: index)
            } else if byte == UInt8(ascii: "]") {
                guard case .array? = containers.popLast() else {
                    throw ReadFailure.invalidPayload("Invalid JSON")
                }
                paths.removeLast()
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
                    throw ReadFailure.invalidPayload("Invalid JSON")
                }
                let strData = data[stringStart..<curr]
                index = data.index(after: curr)

                // Check if string is an object key (followed by optional whitespace then ':')
                var lookahead = index
                while lookahead < end && (data[lookahead] == UInt8(ascii: " ") || data[lookahead] == UInt8(ascii: "\t") || data[lookahead] == UInt8(ascii: "\n") || data[lookahead] == UInt8(ascii: "\r")) {
                    lookahead = data.index(after: lookahead)
                }
                if lookahead < end && data[lookahead] == UInt8(ascii: ":") {
                    let keyStr: String
                    do {
                        keyStr = try CodexUsageDecoder.unescapeJSONString(strData)
                    } catch {
                        throw ReadFailure.invalidPayload("Invalid JSON key")
                    }

                    // Keys compare as Swift Strings, so canonically equal keys reject on purpose, because bridging to
                    // [String: Any] would merge them silently (scratch/codex-free-resets-2026-10-09/KEY-EQUALITY.md,
                    // measured 9 Oct 2026).
                    if case .object(var keys)? = containers.last {
                        if keys.contains(keyStr) {
                            throw ReadFailure.invalidPayload("Invalid JSON: duplicate key")
                        }
                        keys.insert(keyStr)
                        containers[containers.count - 1] = .object(keys: keys)
                    }
                    pendingKey = keyStr
                } else {
                    pendingKey = nil
                }
            } else if byte == UInt8(ascii: "-") || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) {
                // A number outside a string. Decimal holds 38 significant digits and rounds a longer token with no
                // error, for example 847.0…01 with fifty zeros decodes as exactly 847 (found by Codex P2 on PR #14, 13 Oct 2026). So the
                // mantissa's significant digits are counted, and a token past 30 at a path the caller reads exactly is
                // refused. Real replies reach 17, as in the fixture value 233.33147400000001.
                var significant = 0
                var leading = true
                var inExponent = false
                while index < end {
                    let b = data[index]
                    if b == UInt8(ascii: "e") || b == UInt8(ascii: "E") {
                        inExponent = true
                    } else if b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") {
                        if !inExponent && !(leading && b == UInt8(ascii: "0")) {
                            leading = false
                            significant += 1
                        }
                    } else if b != UInt8(ascii: "-") && b != UInt8(ascii: "+") && b != UInt8(ascii: ".") {
                        break
                    }
                    index = data.index(after: index)
                }
                if let key = pendingKey, exactNumberPaths.contains((paths.last ?? []) + [key]), significant > 30 {
                    throw ReadFailure.invalidPayload("Invalid JSON: number too long")
                }
                pendingKey = nil
            } else {
                index = data.index(after: index)
            }
        }

        guard containers.isEmpty else {
            throw ReadFailure.invalidPayload("Invalid JSON")
        }
    }

    public static func decode(_ data: Data) throws -> FreeResets {
        try validateDuplicateKeysAndStructure(data)

        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw ReadFailure.invalidPayload("Invalid JSON")
        }

        guard let root = jsonObject as? [String: Any] else {
            throw ReadFailure.invalidPayload("Invalid root: expected object")
        }

        guard let countVal = root["available_count"] else {
            throw ReadFailure.invalidPayload("Invalid available_count: missing")
        }
        guard let countNum = countVal as? NSNumber, !CodexUsageDecoder.isJSONBoolean(countNum) else {
            throw ReadFailure.invalidPayload("Invalid available_count: expected integer")
        }
        let intVal = countNum.intValue
        if countNum.doubleValue != Double(intVal) || intVal < 0 {
            throw ReadFailure.invalidPayload("Invalid available_count: expected non-negative integer")
        }

        guard let creditsVal = root["credits"] else {
            throw ReadFailure.invalidPayload("Invalid credits: missing")
        }
        guard let creditsList = creditsVal as? [Any] else {
            throw ReadFailure.invalidPayload("Invalid credits: expected array")
        }

        var availableExpiries: [Date] = []
        var availableCount = 0

        for creditAny in creditsList {
            guard let credit = creditAny as? [String: Any] else {
                throw ReadFailure.invalidPayload("Invalid credit: expected object")
            }
            guard let statusVal = credit["status"] else {
                throw ReadFailure.invalidPayload("Invalid credit status: missing")
            }
            guard let status = statusVal as? String else {
                throw ReadFailure.invalidPayload("Invalid credit status: expected string")
            }

            switch status {
            case "available":
                guard let isSupportedVal = credit["is_supported_by_plan"] else {
                    throw ReadFailure.invalidPayload("Invalid credit is_supported_by_plan: missing")
                }
                guard CodexUsageDecoder.isJSONBoolean(isSupportedVal), let isSupported = isSupportedVal as? Bool else {
                    throw ReadFailure.invalidPayload("Invalid credit is_supported_by_plan: expected boolean")
                }
                if !isSupported {
                    // A shape not seen in the 8 Oct capture fails the resets read rather than being guessed at.
                    throw ReadFailure.unsupportedPayload("Unsupported credit is_supported_by_plan: false")
                }

                guard let expiresAtVal = credit["expires_at"] else {
                    throw ReadFailure.invalidPayload("Invalid credit expires_at: missing")
                }
                guard let expiresAtStr = expiresAtVal as? String else {
                    throw ReadFailure.invalidPayload("Invalid credit expires_at: expected string")
                }
                let expiryDate: Date
                do {
                    expiryDate = try ProviderTimestamp.parse(expiresAtStr)
                } catch {
                    throw ReadFailure.invalidPayload("Invalid credit expires_at: unparseable timestamp")
                }

                // The 8 Oct capture showed only this category. Another one is not counted as a Codex free reset,
                // because the card would name a reset this plan has never seen (Codex, PR #8, 9 Oct 2026).
                guard let resetTypeVal = credit["reset_type"] else {
                    throw ReadFailure.invalidPayload("Invalid credit reset_type: missing")
                }
                guard let resetType = resetTypeVal as? String else {
                    throw ReadFailure.invalidPayload("Invalid credit reset_type: expected string")
                }
                guard resetType == "codex_rate_limits" else {
                    throw ReadFailure.unsupportedPayload("Unsupported credit reset_type")
                }

                availableExpiries.append(expiryDate)
                availableCount += 1

            case "redeeming", "redeemed", "expired":
                break

            default:
                throw ReadFailure.unsupportedPayload("Unsupported credit status")
            }
        }

        // Two counts that disagree cannot both be shown honestly.
        guard intVal == availableCount else {
            throw ReadFailure.invalidPayload("Invalid available_count: does not match the credits list")
        }

        return .available(expiries: availableExpiries)
    }
}
