import Foundation
import UsageBarDomain
import UsageBarProviders

public enum ClaudeDesktopIPC {
    /// Maximum allowed stdout bytes for helper IPC response.
    /// The helper emits a single JSON line with up to six usage windows, optional cloud credit, free resets,
    /// monthly extra usage spend and purchased credit (or a failure descriptor);
    /// serialised names are at most 256 bytes each and six windows stay under 2,000 bytes,
    /// well under maxStdoutPayloadBytes (4096).
    public static let maxStdoutPayloadBytes = 4096

    /// The local reasons `ClaudeDesktopLocalReader` returns with a SQLite result code.
    static let sqliteCodeReasons: Set<String> = [
        "sqlite_open_failed", "temp_store_failed", "transaction_failed", "schema_projection_unavailable",
        "metadata_read_failed", "cookie_read_failed"
    ]

    static func isAuxiliaryDetail(_ detail: String, fixedDetails: Set<String>) -> Bool {
        if fixedDetails.contains(detail) {
            return true
        }
        if detail.hasPrefix("HTTP ") {
            let suffix = detail.dropFirst("HTTP ".count)
            if suffix.count == 3,
               suffix.allSatisfy({ ($0.asciiValue.map { (0x30...0x39).contains($0) }) ?? false }),
               detail != "HTTP 200" {
                return true
            }
        }
        return UsageHTTPTransportMechanics.isLoadDataFailureDetail(detail)
    }

    static func isFreeResetsDetail(_ detail: String) -> Bool {
        isAuxiliaryDetail(detail, fixedDetails: ClaudeFreeResetsDecoder.fixedDetails)
    }

    static func isPurchasedCreditDetail(_ detail: String) -> Bool {
        isAuxiliaryDetail(detail, fixedDetails: ClaudePurchasedCreditDecoder.fixedDetails)
    }

    private static func cleanupToken(_ cleanup: CleanupOutcome) -> String {
        switch cleanup {
        case .clean: return "clean"
        case .unconfirmed: return "unconfirmed"
        case .drainTimedOut: return "drain_timed_out"
        case .statusLostECHILD: return "status_lost"
        case .waitFailed: return "wait_failed"
        case .signalFailed: return "signal_failed"
        case .closeFailed: return "close_failed"
        }
    }

    public static func mapRunnerError(_ error: Error) -> ReadFailure {
        if let readFailure = error as? ReadFailure {
            return readFailure
        }
        if let runFailure = error as? SecurityRunFailure {
            let base = mapSecurityProcessError(runFailure.cause)
            switch base {
            case .transport(let detail):
                return .transport("\(detail)_close_failed")
            case .invalidPayload(let detail):
                return .invalidPayload("\(detail)_close_failed")
            case .unavailable(let reason):
                return .unavailable(reason)
            default:
                return .transport("claude_desktop_helper_runner_close_failed")
            }
        }
        if let procError = error as? SecurityProcessError {
            return mapSecurityProcessError(procError)
        }
        return .transport("claude_desktop_helper_runner_unknown")
    }

    private static func normalizeStream(_ stream: String) -> String {
        switch stream {
        case "stdout": return "stdout"
        case "stderr": return "stderr"
        default: return "unknown_stream"
        }
    }

    private static func mapSecurityProcessError(_ error: SecurityProcessError) -> ReadFailure {
        switch error {
        case .binaryNotFound:
            return .unavailable(.providerBinaryMissing)
        case .spawnFailed:
            return .unavailable(.providerSpawnFailed("claude_desktop_helper_spawn_failed"))
        case .outputCapExceeded(let stream, _, let cleanup):
            let normalized = normalizeStream(stream)
            return .invalidPayload("claude_desktop_helper_output_cap_\(normalized)_\(cleanupToken(cleanup))")
        case .timedOut(_, let cleanup):
            return .transport("claude_desktop_helper_runner_timed_out_\(cleanupToken(cleanup))")
        case .outputReadFailed(let stream, _, let cleanup):
            let normalized = normalizeStream(stream)
            return .transport("claude_desktop_helper_runner_output_read_failed_\(normalized)_\(cleanupToken(cleanup))")
        case .outputDrainTimedOut(let childExited):
            return .transport("claude_desktop_helper_runner_output_drain_timed_out_\(childExited ? "child_exited" : "child_running")")
        case .busy:
            return .transport("claude_desktop_helper_runner_busy")
        case .incompatibleSignalDisposition:
            return .transport("claude_desktop_helper_runner_incompatible_signal_disposition")
        case .retainedChildUnresolved:
            return .transport("claude_desktop_helper_runner_retained_child_unresolved")
        case .waitFailed:
            return .transport("claude_desktop_helper_runner_wait_failed")
        case .signalFailed:
            return .transport("claude_desktop_helper_runner_signal_failed")
        case .closeFailed:
            return .transport("claude_desktop_helper_runner_close_failed")
        }
    }

    public static func decodeExecutionOutput(_ output: SecurityExecutionOutput) throws -> ClaudeDesktopHelperOutcome {
        // Classify termination outcome first before stdout/stderr inspection.
        // A child process killed by SIGALRM (_exit(124)) in the middle of a network call
        // produces empty stdout. If stdout were inspected before termination, exit 124
        // would be misclassified as an invalidPayload("empty_stdout") rather than a
        // transport failure ("collect_deadline"), destroying the short startup retry.
        switch output.termination {
        case .exit(124):
            throw ReadFailure.transport("claude_desktop_helper_collect_deadline")
        case .exit(2):
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_argument_rejected")
        case .exit(0), .exit(1):
            break
        case .exit:
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_unexpected_exit")
        case .unhandledSignal:
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_unhandled_signal")
        }

        // For exit(0) and exit(1), reject non-empty stderr as a protocol failure.
        // The helper writes structured output only to stdout; any stderr indicates
        // abnormal execution (e.g. system diagnostics, unhandled warnings).
        guard output.stderr.isEmpty else {
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_unexpected_stderr")
        }

        guard !output.stdoutData.isEmpty else {
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_empty_stdout")
        }

        guard output.stdoutData.count <= maxStdoutPayloadBytes else {
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_stdout_too_large")
        }

        guard output.stdoutData.last == 0x0A else {
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_missing_newline")
        }

        let jsonBytes = output.stdoutData.dropLast()
        guard !jsonBytes.contains(0x0A) else {
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_multiple_lines")
        }

        guard let jsonObject = try? JSONSerialization.jsonObject(with: jsonBytes, options: []) as? [String: Any] else {
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_json")
        }

        // Canonical sortedKeys check: verify exact serialization matches input bytes
        // to prevent non-canonical representation, extraneous whitespace, or duplicate keys.
        guard let reEncoded = try? JSONSerialization.data(withJSONObject: jsonObject, options: [.sortedKeys]),
              reEncoded == jsonBytes else {
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_noncanonical_json")
        }

        // Version check: v must be 2. NSNumber.intValue truncates floating point numbers (e.g. 2.5 -> 2), so the check
        // compares doubleValue. It still accepts an exact NSDecimalNumber that rounds to 2, such as 2.000000000000000000001
        // (fix-p2d/small.log, 15 Oct 2026). That is tolerated: v only selects the protocol and is never shown.
        guard let rawV = jsonObject["v"] as? NSNumber,
              CFGetTypeID(rawV as CFTypeRef) != CFBooleanGetTypeID() else {
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_version_type")
        }
        guard rawV.doubleValue == 2.0 else {
            throw ReadFailure.unsupportedPayload("claude_desktop_helper_protocol_unsupported_version")
        }

        guard let kind = jsonObject["kind"] as? String else {
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_missing_kind")
        }

        switch output.termination {
        case .exit(0):
            // Exit 0 only accepted with success
            guard kind == "success" else {
                throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_failure_on_exit_0")
            }
            let keys = Set(jsonObject.keys)
            let baseKeys: Set<String> = ["v", "kind", "windows"]
            guard baseKeys.isSubset(of: keys),
                  keys.subtracting(baseKeys).isSubset(of: ["cloud_credit", "free_resets", "monthly_spend", "purchased_credit"]) else {
                throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_unexpected_keys")
            }
            guard let rawWindows = jsonObject["windows"] as? [[String: Any]],
                  !rawWindows.isEmpty,
                  rawWindows.count <= 6 else {
                throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_windows")
            }

            var seenIDs = Set<String>()
            var parsedWindows: [ClaudeDesktopHelperWindowPayload] = []
            var hasCoreWindow = false
            for winDict in rawWindows {
                guard let id = winDict["id"] as? String else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_window_keys_invalid")
                }
                let isCore = ClaudeUsageDecoder.isCoreWindowID(id)
                let isScoped = ClaudeUsageDecoder.isScopedWindowID(id)

                guard isCore || isScoped else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_unknown_window_id")
                }

                var poolDisplayName: String? = nil
                if isCore {
                    guard Set(winDict.keys) == Set(["id", "reset_unix_seconds", "used"]) else {
                        throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_window_keys_invalid")
                    }
                    hasCoreWindow = true
                } else {
                    guard Set(winDict.keys) == Set(["id", "reset_unix_seconds", "used", "pool_display_name"]) else {
                        throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_window_keys_invalid")
                    }
                    guard let name = winDict["pool_display_name"] as? String,
                          !name.isEmpty,
                          name.utf8.count <= ClaudeUsageDecoder.maxScopedPoolNameBytes,
                          sanitizeDisplayString(name) == name else {
                        throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_pool_display_name")
                    }
                    poolDisplayName = name
                }

                let (inserted, _) = seenIDs.insert(id)
                guard inserted else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_duplicate_window_id")
                }
                guard let rawUsed = winDict["used"] as? NSNumber,
                      CFGetTypeID(rawUsed as CFTypeRef) != CFBooleanGetTypeID() else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_used_type")
                }
                let used = rawUsed.doubleValue
                guard used.isFinite, used >= 0.0, used <= 100.0 else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_used_out_of_range")
                }

                guard let rawReset = winDict["reset_unix_seconds"] as? NSNumber,
                      CFGetTypeID(rawReset as CFTypeRef) != CFBooleanGetTypeID() else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_reset_type")
                }
                let reset = rawReset.doubleValue
                guard reset.isFinite else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_reset_not_finite")
                }
                let date = Date(timeIntervalSince1970: reset)
                guard date.timeIntervalSince1970.isFinite, date.timeIntervalSinceReferenceDate.isFinite else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_reset_date_invalid")
                }
                parsedWindows.append(ClaudeDesktopHelperWindowPayload(id: id, used: used, resetUnixSeconds: reset, poolDisplayName: poolDisplayName))
            }

            guard hasCoreWindow else {
                throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_core_window_missing")
            }

            let cloudCredit: CloudCredit
            if let rawCredit = jsonObject["cloud_credit"] {
                guard let creditDict = rawCredit as? [String: Any],
                      Set(creditDict.keys) == Set(["limit_dollars", "remaining_dollars", "expires_unix_seconds", "locked"]) else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_cloud_credit")
                }

                guard let limitNum = creditDict["limit_dollars"] as? NSNumber,
                      CFGetTypeID(limitNum as CFTypeRef) != CFBooleanGetTypeID() else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_cloud_credit")
                }
                let limit = limitNum.doubleValue

                guard let remainingNum = creditDict["remaining_dollars"] as? NSNumber,
                      CFGetTypeID(remainingNum as CFTypeRef) != CFBooleanGetTypeID() else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_cloud_credit")
                }
                let remaining = remainingNum.doubleValue

                guard let expiresNum = creditDict["expires_unix_seconds"] as? NSNumber,
                      CFGetTypeID(expiresNum as CFTypeRef) != CFBooleanGetTypeID() else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_cloud_credit")
                }
                let expires = expiresNum.doubleValue
                // JSON cannot carry non-finite numbers (NaN, Infinity), so upstream JSONSerialization
                // rejects them before this parser. This finite-expiry guard cannot be reached through JSON,
                // but matches the reset_unix_seconds guard beside it.
                guard expires.isFinite else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_cloud_credit")
                }
                let expiresDate = Date(timeIntervalSince1970: expires)
                guard expiresDate.timeIntervalSince1970.isFinite, expiresDate.timeIntervalSinceReferenceDate.isFinite else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_cloud_credit")
                }

                guard let lockedVal = creditDict["locked"],
                      CFGetTypeID(lockedVal as CFTypeRef) == CFBooleanGetTypeID() else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_cloud_credit")
                }
                let locked = (lockedVal as! CFBoolean) == kCFBooleanTrue

                let credit = CloudCredit.granted(
                    limitDollars: limit,
                    remainingDollars: remaining,
                    expiresAt: expiresDate,
                    locked: locked
                )
                guard credit.isValid else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_cloud_credit")
                }
                cloudCredit = credit
            } else {
                cloudCredit = .notGranted
            }

            let freeResets: FreeResets?
            if let rawFreeResets = jsonObject["free_resets"] {
                guard let freeResetsDict = rawFreeResets as? [String: Any],
                      freeResetsDict.count == 1 else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_free_resets")
                }

                if let expiriesList = freeResetsDict["expiries_unix_seconds"] as? [Any] {
                    guard expiriesList.count <= ClaudeFreeResetsDecoder.maxResets else {
                        throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_free_resets")
                    }
                    var expiries: [Date] = []
                    for item in expiriesList {
                        guard let num = item as? NSNumber,
                              CFGetTypeID(num as CFTypeRef) != CFBooleanGetTypeID() else {
                            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_free_resets")
                        }
                        let sec = num.doubleValue
                        guard sec.isFinite else {
                            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_free_resets")
                        }
                        let date = Date(timeIntervalSince1970: sec)
                        guard date.timeIntervalSince1970.isFinite, date.timeIntervalSinceReferenceDate.isFinite else {
                            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_free_resets")
                        }
                        expiries.append(date)
                    }
                    freeResets = .available(expiries: expiries)
                } else if let detail = freeResetsDict["unreadable"] as? String {
                    guard isFreeResetsDetail(detail) else {
                        throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_free_resets")
                    }
                    freeResets = .unreadable(detail)
                } else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_free_resets")
                }
            } else {
                freeResets = nil
            }

            let monthlySpend: MonthlySpend?
            if let rawSpend = jsonObject["monthly_spend"] {
                monthlySpend = try parseMonthlySpend(rawSpend)
            } else {
                monthlySpend = nil
            }

            let purchasedCredit: PurchasedCredit?
            if let rawPurchasedCredit = jsonObject["purchased_credit"] {
                purchasedCredit = try parsePurchasedCredit(rawPurchasedCredit)
            } else {
                purchasedCredit = nil
            }

            return .success(
                windows: parsedWindows,
                cloudCredit: cloudCredit,
                freeResets: freeResets,
                monthlySpend: monthlySpend,
                purchasedCredit: purchasedCredit
            )

        case .exit(1):
            // Exit 1 only accepted with recognized failure
            guard kind == "failure" else {
                throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_success_on_exit_1")
            }
            guard let reason = jsonObject["reason"] as? String else {
                throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_missing_reason")
            }

            if reason == "rate_limited" {
                guard Set(jsonObject.keys) == Set(["v", "kind", "reason", "retry_after_unix_seconds"]) else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_unexpected_keys_in_429")
                }
                guard let rawRetry = jsonObject["retry_after_unix_seconds"] as? NSNumber,
                      CFGetTypeID(rawRetry as CFTypeRef) != CFBooleanGetTypeID() else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_retry_after_type")
                }
                let retry = rawRetry.doubleValue
                guard retry.isFinite, retry >= 0 else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_retry_after_not_finite")
                }
                return .failure(reason: reason, retryAfterUnixSeconds: retry)
            } else if reason == "organizations_transport" || reason == "usage_transport" {
                // The one failure with a detail: the formatter's own text, accepted only if the app's formatter
                // would produce it (plan 2026-10-02-claude-failure-detail.md, change 5).
                guard Set(jsonObject.keys) == Set(["v", "kind", "reason", "detail"]) else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_unexpected_keys_in_transport_failure")
                }
                guard let detail = jsonObject["detail"] as? String,
                      UsageHTTPTransportMechanics.isLoadDataFailureDetail(detail) else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_transport_detail")
                }
                return .failure(reason: reason, retryAfterUnixSeconds: nil, detail: detail)
            } else if Self.sqliteCodeReasons.contains(reason), jsonObject["sqlite_code"] != nil {
                // The code crosses as a number and the app writes the words, so the helper still sends no free text.
                guard Set(jsonObject.keys) == Set(["v", "kind", "reason", "sqlite_code"]) else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_unexpected_keys_in_sqlite_failure")
                }
                // wholeNumber reads the exact text: through doubleValue, 14.000000000000000001 passed as 14 (Codex HS-1).
                guard let rawCode = jsonObject["sqlite_code"] as? NSNumber,
                      let code = wholeNumber(rawCode, in: Int(Int32.min)...Int(Int32.max)) else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_sqlite_code")
                }
                return .failure(reason: reason, retryAfterUnixSeconds: nil, detail: "SQLite \(code)")
            } else {
                guard Set(jsonObject.keys) == Set(["v", "kind", "reason"]) else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_unexpected_keys_in_failure")
                }
                return .failure(reason: reason, retryAfterUnixSeconds: nil)
            }

        default:
            // Handled before stdout/stderr inspection
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_unreachable")
        }
    }

    // Reads the number's text, never doubleValue. JSONSerialization keeps a long fraction as an exact NSDecimalNumber,
    // which passes the canonical check. Through doubleValue it looked whole, then intValue wrapped it:
    // 847.000000000000000001 read as -1, 3500.000000000000000001 as -4, 2.000000000000000000001 as 0 (Codex P2 on PR #14,
    // measured 14-15 Oct 2026, scratch/claude-prepaid-credits-2026-10-12/fix-p2d/; the first two re-measured with
    // stand-in figures on 1 Dec 2026, scratch/going-public-2026-12-01/intvalue-wrap-remeasure.md). The text is safe to parse for every
    // class that gets here (Fable's plan review, same folder). An integer-backed number and an NSDecimalNumber print
    // their exact value. A Double-backed one always prints a "." or an "e": the canonical check passes a whole Double
    // only as plain digits, which parse as an integer and never as a Double, or as an "e" form such as 1e+20.
    // Int(_:) refuses a "." or an "e", and any value past Int.max.
    private static func wholeNumber(_ number: NSNumber, in range: ClosedRange<Int>) -> Int? {
        guard CFGetTypeID(number as CFTypeRef) != CFBooleanGetTypeID(),
              let value = Int(number.stringValue),
              range.contains(value) else {
            return nil
        }
        return value
    }

    private static func isValidCurrencyCode(_ str: String) -> Bool {
        str.count == 3 && str.allSatisfy { $0.isASCII && $0.isUppercase }
    }

    private static func parseMonthlySpend(_ raw: Any) throws -> MonthlySpend {
        guard let dict = raw as? [String: Any] else {
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_monthly_spend")
        }
        if Set(dict.keys) == Set(["off"]) {
            guard let rawOff = dict["off"],
                  CFGetTypeID(rawOff as CFTypeRef) == CFBooleanGetTypeID(),
                  (rawOff as! CFBoolean) == kCFBooleanTrue else {
                throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_monthly_spend")
            }
            return .off
        } else if Set(dict.keys) == Set(["used_minor_units", "limit_minor_units", "decimal_places", "currency"]) {
            guard let usedNum = dict["used_minor_units"] as? NSNumber,
                  let used = wholeNumber(usedNum, in: 0...1_000_000_000),
                  let limitNum = dict["limit_minor_units"] as? NSNumber,
                  let limit = wholeNumber(limitNum, in: 0...1_000_000_000),
                  let scaleNum = dict["decimal_places"] as? NSNumber,
                  let scale = wholeNumber(scaleNum, in: 0...4),
                  let currency = dict["currency"] as? String,
                  isValidCurrencyCode(currency) else {
                throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_monthly_spend")
            }
            // The bounds above are the ones MonthlySpend.isValid holds, so the value is valid by construction.
            return .on(usedMinorUnits: used, limitMinorUnits: limit, decimalPlaces: scale, currency: currency)
        } else {
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_monthly_spend")
        }
    }

    private static func parsePurchasedCredit(_ raw: Any) throws -> PurchasedCredit {
        guard let dict = raw as? [String: Any] else {
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_purchased_credit")
        }
        if Set(dict.keys) == Set(["minor_units", "exponent", "currency"]) {
            guard let minorNum = dict["minor_units"] as? NSNumber,
                  let minorUnits = wholeNumber(minorNum, in: 0...1_000_000_000),
                  let expNum = dict["exponent"] as? NSNumber,
                  let exponent = wholeNumber(expNum, in: 0...4),
                  let currency = dict["currency"] as? String,
                  isValidCurrencyCode(currency) else {
                throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_purchased_credit")
            }
            // The bounds above are the ones PurchasedCredit.isValid holds, so the value is valid by construction.
            return .balance(minorUnits: minorUnits, exponent: exponent, currency: currency)
        } else if Set(dict.keys) == Set(["unreadable"]) {
            guard let detail = dict["unreadable"] as? String,
                  isPurchasedCreditDetail(detail) else {
                throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_purchased_credit")
            }
            return .unreadable(detail)
        } else {
            throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_purchased_credit")
        }
    }
}
