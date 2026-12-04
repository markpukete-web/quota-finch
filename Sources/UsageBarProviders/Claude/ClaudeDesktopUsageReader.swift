import Foundation
import UsageBarDomain

public final class ClaudeDesktopUsageReader: UsageReader, Sendable {
    public let descriptor: ReaderDescriptor
    private let collector: any ClaudeDesktopCollecting

    // Collection cost is declared .free based on the quiet live observation
    // (2026-09-12 22:44:57–22:45:30 Brisbane, scratch/claude-desktop-network/lead-evidence/selected-org-quiet-live-observation.json,
    // exit 0, renewal absent). A background /usr/bin/claude CLI probe opens a billable
    // five-hour usage window and destroys the scheme Mark anchors his day around,
    // whereas a read-only HTTPS GET with the existing browser session cookie to
    // claude.ai does not start a model session or incur cost. The inactive-window
    // observation remains a still-pending gate, matching KeychainReadOnlyCredentialSource.swift.
    // The helper sends the free-reset query only inside a five-hour window it has just read as open. The window test
    // of 12 Oct 2026 sent the query once with no window open, at 22:53 Brisbane, and no window opened: `success`
    // (scratch/claude-window-test-2026-10-12/RUNBOOK.md, "Result"). That is one observation on one day, so the
    // helper's 60 s margin stays. Removing it is a separate change.
    // The balance request is sent only inside a window the helper has just read as open. Its window test sent it once
    // with no window open, 14 Oct 2026 22:17 Brisbane: `success` (scratch/claude-window-test-balance/RUNBOOK.md, "Result").
    public static let defaultDescriptor = try! ReaderDescriptor(
        provider: .claude,
        presentation: ProviderPresentation(
            displayName: "Claude",
            compactLabel: "CL",
            accessibilityName: "Claude",
            corePool: ClaudeUsageDecoder.subscriptionPoolID
        ),
        source: try! SourceID(validating: "claude.desktop.usage"),
        sourceDisplayName: "Claude Desktop",
        cost: .free,
        pollInterval: 300,
        minimumInterval: 30
    )

    public init(
        collector: any ClaudeDesktopCollecting,
        descriptor: ReaderDescriptor = ClaudeDesktopUsageReader.defaultDescriptor
    ) {
        self.collector = collector
        self.descriptor = descriptor
    }

    public func read() async throws -> ProviderReading {
        try await read(intent: .scheduled)
    }

    public func read(intent: Intent) async throws -> ProviderReading {
        try Task.checkCancellation()
        let outcome = try await collector.collect()
        try Task.checkCancellation()

        switch outcome {
        case .success(let windowPayloads, let cloudCredit, let freeResets, let monthlySpend, let purchasedCredit):
            var windows: [UsageWindow] = []
            var pools: [QuotaPoolInfo] = [ClaudeUsageDecoder.subscriptionPool]
            var hasCoreWindow = false
            for wp in windowPayloads {
                guard let percentage = try? Percentage(used: wp.used) else {
                    throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_used_out_of_range")
                }
                let resetsAt = Date(timeIntervalSince1970: wp.resetUnixSeconds)
                let isCore = ClaudeUsageDecoder.isCoreWindowID(wp.id)
                if isCore {
                    let window: UsageWindow
                    do {
                        window = try ClaudeUsageDecoder.makeWindow(id: wp.id, used: percentage, resetsAt: resetsAt)
                    } catch {
                        throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_unknown_window_id")
                    }
                    guard wp.poolDisplayName == nil else {
                        throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_window_keys_invalid")
                    }
                    windows.append(window)
                    hasCoreWindow = true
                } else {
                    let window: UsageWindow
                    do {
                        window = try ClaudeUsageDecoder.makeScopedWindow(id: wp.id, used: percentage, resetsAt: resetsAt)
                    } catch {
                        throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_unknown_window_id")
                    }
                    guard let displayName = wp.poolDisplayName else {
                        throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_window_keys_invalid")
                    }
                    windows.append(window)
                    pools.append(QuotaPoolInfo(pool: window.pool, displayName: displayName))
                }
            }
            guard !windows.isEmpty else {
                throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_invalid_windows")
            }
            guard hasCoreWindow else {
                throw ReadFailure.invalidPayload("claude_desktop_helper_protocol_core_window_missing")
            }
            return ProviderReading(
                windows: windows,
                pools: pools,
                freeResets: freeResets,
                cloudCredit: cloudCredit,
                monthlySpend: monthlySpend,
                purchasedCredit: purchasedCredit
            )

        case .failure(let reason, let retryAfterUnixSeconds, let detail):
            throw Self.mapFailureReason(reason, retryAfterUnixSeconds: retryAfterUnixSeconds, detail: detail)
        }
    }

    // `detail` has no default, so a caller cannot drop the transport detail by forgetting it.
    public static func mapFailureReason(_ reason: String, retryAfterUnixSeconds: Double?, detail: String?) -> ReadFailure {
        switch reason {
        // Access-Core outcomes
        case "missing":
            return .unavailable(.credentialMissing)
        case "permission-required":
            return .unavailable(.authorizationNeededNotAsked)
        case "declined":
            return .unavailable(.authorizationDeclined)
        case "invalid-data":
            return .unavailable(.credentialUnreadable)
        case "interaction-control-failed", "interaction-restore-failed", "suppression-unavailable", "other":
            return .transport("claude_desktop_keychain_\(reason)")

        // Local validator outcomes
        case "absent", "missing_session_key":
            return .unavailable(.credentialMissing)
        case "expired":
            return .authenticationRequired(remedy: "Open Claude Desktop and sign in again")
        case "invalid_password_data", "key_derivation_failed", "decryption_failed", "invalid_cookie_octets", "invalid_last_active_org", "missing_validated_credentials":
            return .unavailable(.credentialUnreadable)
        // `detail` is "SQLite <code>" for the six reasons that carry a result code, and nil for the rest.
        case "schema_projection_unavailable", "schema_missing", "schema_version_unsupported", "invalid_schema_metadata", "invalid_column_type", "invalid_cookie_identity", "missing_last_active_org", "candidate_count_bound", "duplicate_applicable_cookie":
            return .unsupportedPayload("claude_desktop_local_\(reason)" + (detail.map { ": \($0)" } ?? ""))
        case "blob_copy_bound", "blob_size_exceeded", "invalid_cookie_flags", "insecure_cookie", "httponly_required", "invalid_expiry":
            return .invalidPayload("claude_desktop_local_\(reason)")
        case "unsafe_parent_metadata", "unsafe_file_metadata", "file_size_bound", "file_identity_changed", "wal_without_shm", "sqlite_open_failed", "temp_store_failed", "transaction_failed", "metadata_read_failed", "cookie_read_failed", "invalid_current_time":
            return .transport("claude_desktop_local_\(reason)" + (detail.map { ": \($0)" } ?? ""))

        // Network outcomes
        case "organizations_http_401", "organizations_http_403", "usage_http_401", "usage_http_403":
            return .authenticationRequired(remedy: "Open Claude Desktop and sign in again")
        case "rate_limited":
            let deadline = retryAfterUnixSeconds.map { Date(timeIntervalSince1970: $0) } ?? Date().addingTimeInterval(300)
            return .rateLimited(until: deadline)
        case "organizations_route":
            return .transport("claude_desktop_organizations_route")
        case "organizations_response":
            return .transport("claude_desktop_organizations_response")
        case "organizations_cloudflare_challenge", "usage_cloudflare_challenge":
            // A network condition, not a sign-out: signing in again would not clear it (12 Nov 2026).
            return .transport("claude_desktop_\(reason)")
        case "organizations_body_too_large", "usage_body_too_large":
            return .invalidPayload("claude_desktop_\(reason)")
        case "organizations_transport", "usage_transport":
            return .transport("claude_desktop_\(reason)" + (detail.map { ": \($0)" } ?? ""))
        case "usage_route":
            return .transport("claude_desktop_usage_route")
        case "usage_response":
            return .transport("claude_desktop_usage_response")
        case "organizations_shape":
            return .unsupportedPayload("claude_desktop_organizations_shape")
        case "selected_org_not_member":
            return .unsupportedPayload("claude_desktop_selected_org_not_member")
        case "usage_payload_too_deep":
            return .invalidPayload("claude_desktop_usage_payload_too_deep")
        case "usage_limits_invalid":
            return .invalidPayload("claude_desktop_usage_limits_invalid")
        case "usage_scoped_limit_invalid":
            return .invalidPayload("claude_desktop_usage_scoped_limit_invalid")
        case "usage_cloud_credit_invalid":
            return .invalidPayload("claude_desktop_usage_cloud_credit_invalid")
        case "usage_duplicate_key":
            return .invalidPayload("claude_desktop_usage_duplicate_key")
        case "usage_number_too_long":
            return .invalidPayload("claude_desktop_usage_number_too_long")
        case "usage_extra_usage_invalid_object":
            return .invalidPayload("claude_desktop_usage_extra_usage_invalid_object")
        case "usage_extra_usage_invalid_enabled":
            return .invalidPayload("claude_desktop_usage_extra_usage_invalid_enabled")
        case "usage_extra_usage_invalid_currency":
            return .invalidPayload("claude_desktop_usage_extra_usage_invalid_currency")
        case "usage_extra_usage_invalid_scale":
            return .invalidPayload("claude_desktop_usage_extra_usage_invalid_scale")
        case "usage_extra_usage_invalid_limit":
            return .invalidPayload("claude_desktop_usage_extra_usage_invalid_limit")
        case "usage_extra_usage_invalid_used":
            return .invalidPayload("claude_desktop_usage_extra_usage_invalid_used")
        case "usage_scoped_limit_count":
            return .unsupportedPayload("claude_desktop_usage_scoped_limit_count")
        case "usage_payload_invalid":
            return .invalidPayload("claude_desktop_usage_payload_invalid")
        case "collect_deadline":
            return .transport("claude_desktop_helper_collect_deadline")

        default:
            if Self.isUnexpectedHTTPStatusReason(reason) {
                return .transport("claude_desktop_\(reason)")
            }
            return .unsupportedPayload("claude_desktop_helper_protocol_unknown_reason")
        }
    }

    /// `<stage>_http_<NNN>`: the helper puts the status in the reason since 2 Oct 2026, so a 500 and a 503 stay apart.
    /// 200 is not a failure, 401 and 403 map to sign-in above, and 429 arrives as `rate_limited`, so none of the four
    /// may arrive here. Digits are checked by `asciiValue`: a `Character` range or `isNumber` admits a "5" carrying a
    /// combining mark (Fable, plan confirmation N1), and the token must stay ASCII.
    static func isUnexpectedHTTPStatusReason(_ reason: String) -> Bool {
        guard let prefix = ["organizations_http_", "usage_http_"].first(where: { reason.hasPrefix($0) }) else {
            return false
        }
        let suffix = reason.dropFirst(prefix.count)
        guard suffix.count == 3,
              suffix.allSatisfy({ ($0.asciiValue.map { (0x30...0x39).contains($0) }) ?? false }),
              let value = Int(String(suffix)) else {
            return false
        }
        return ![200, 401, 403, 429].contains(value)
    }
}
