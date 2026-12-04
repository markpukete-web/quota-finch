import Darwin
import Foundation
import UsageBarDomain
import UsageBarProviders
import UsageBarRuntime

/// Default wall-clock execution budget for the helper process (14 seconds).
/// The runner's 15 s deadline is computed before pipe/spawn setup (SecurityCLICredentialSource.swift:296-302)
/// while the child's clock starts after exec, so an equal budget makes the parent expire first every time;
/// one second under, the child's own _exit(124) (no output) is the normal deadline outcome and the runner's
/// timedOut is the backstop; both map to transport.
public let defaultTotalCollectionBudgetSeconds: TimeInterval = 14.0

/// Maximum HTTP response body bytes permitted for claude.ai API responses (64 KiB).
/// Organization lists and usage responses are compact JSON (< 8 KiB); 65,536 bytes strictly
/// bounds memory consumption against malicious or corrupt upstream responses.
public let maxHTTPResponseBodyBytes = 65_536

/// Default retry delay (5 minutes = 300 seconds) when HTTP 429 response omits a valid Retry-After.
/// Matches provider backoff expectations without overwhelming endpoints.
public let defaultRateLimitBackoffSeconds: TimeInterval = 300.0

/// The free-reset query goes only to a five-hour window that resets more than this long after the helper's own read.
/// It is defence in depth, not proof: about 1 s of jitter in the reported reset, the 5 s session timeout, and the
/// rest for the Mac's clock running behind the server's (scratch/claude-free-reset-2026-10-10/FINDINGS.md §2-3).
/// Since 13 Oct the purchased-credit request reads it too, through `auxiliarySkip`: both stages share one margin.
public let freeResetsWindowMarginSeconds: TimeInterval = 60.0

/// The least budget left that still admits the free-reset query: its 5 s session timeout, up to 1 s lost because
/// the deadline alarm is set in whole seconds, and 1 s to decode and print before the alarm ends the process.
/// Since 13 Oct each of the two auxiliary stages, free resets then purchased credit, needs this much on its own.
public let freeResetsMinimumRemainingSeconds: TimeInterval = 7.0

public struct HelperClock: Sendable {
    public let wallNow: @Sendable () -> Date
    public let continuousRemaining: @Sendable () -> TimeInterval

    public init(
        wallNow: @escaping @Sendable () -> Date = { Date() },
        continuousRemaining: @escaping @Sendable () -> TimeInterval
    ) {
        self.wallNow = wallNow
        self.continuousRemaining = continuousRemaining
    }

    public static func live(budgetSeconds: TimeInterval = defaultTotalCollectionBudgetSeconds) -> HelperClock {
        let clock = ContinuousClock()
        let start = clock.now
        return HelperClock(
            wallNow: { Date() },
            continuousRemaining: {
                let elapsed = start.duration(to: clock.now)
                let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000_000
                return max(0, budgetSeconds - elapsedSeconds)
            }
        )
    }
}

public typealias HelperAlarmFn = @Sendable (UInt32) -> UInt32

private struct LocalNetworkCredentials {
    let sessionKey: SecretString
    let organizationID: SecretString
}

private final class CredentialCaptureHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var credentials: LocalNetworkCredentials?

    func capture(sessionKeyData: Data, organizationData: Data) -> Bool {
        guard isValidCookieOctets(sessionKeyData),
              let sessionKey = String(data: sessionKeyData, encoding: .utf8),
              let canonicalOrganization = canonicalUUIDPayload(organizationData),
              let organization = String(data: canonicalOrganization, encoding: .utf8) else {
            return false
        }
        lock.lock()
        defer { lock.unlock() }
        guard credentials == nil else { return false }
        credentials = LocalNetworkCredentials(
            sessionKey: SecretString(sessionKey),
            organizationID: SecretString(organization)
        )
        return true
    }

    func get() -> LocalNetworkCredentials? {
        lock.lock()
        defer { lock.unlock() }
        return credentials
    }
}

private enum StageExecutionResult {
    case success(Data)
    // Only the transport failure carries a detail; every other reason names its cause in full.
    case failure(reason: String, retryAfter: Double?, detail: String? = nil)
}

private func performStage(
    url: URL,
    policy: HTTPRoutePolicy,
    stageName: String,
    session: URLSession,
    sessionKey: SecretString,
    clock: HelperClock
) async -> StageExecutionResult {
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    // One of two .reveal() sites in helper collection (sessionKey here for HTTP Cookie header,
    // and organizationID in dispatchHelperCLI for membership check and URL routing, a consequence of F18a).
    request.setValue("sessionKey=\(sessionKey.reveal())", forHTTPHeaderField: "Cookie")

    do {
        try UsageHTTPTransportMechanics.validateURL(url, against: policy)
        try UsageHTTPTransportMechanics.validateMethod(request.httpMethod ?? "", expected: "GET")
    } catch {
        return .failure(reason: "\(stageName)_route", retryAfter: nil)
    }

    let data: Data
    let response: URLResponse
    do {
        (data, response) = try await UsageHTTPTransportMechanics.loadData(
            session: session,
            request: request,
            maxBytes: maxHTTPResponseBodyBytes,
            onAccumulatedBytes: nil
        )
    } catch ReadFailure.invalidPayload {
        // loadData throws invalidPayload only for a body over the cap. It is the reply that is wrong, not the
        // network, so it backs off as a payload fault instead of taking the startup transport retry. Before
        // 12 Nov 2026 it was reported as "<stage>_transport".
        return .failure(reason: "\(stageName)_body_too_large", retryAfter: nil)
    } catch {
        // loadData has already formatted the error (offline, timed out, and the code); keep it, so a failed read
        // can be explained from the log. Before 2 Oct 2026 every cause read the same.
        return .failure(
            reason: "\(stageName)_transport",
            retryAfter: nil,
            detail: UsageHTTPTransportMechanics.loadDataFailureDetail(for: error)
        )
    }

    guard let httpResponse = response as? HTTPURLResponse else {
        return .failure(reason: "\(stageName)_response", retryAfter: nil)
    }

    // HTTP status classification
    if httpResponse.statusCode == 429 {
        let retryDate = UsageHTTPTransportMechanics.parseRetryAfter(
            httpResponse: httpResponse,
            now: clock.wallNow(),
            maxDeltaSeconds: nil,
            allowPastDates: true
        ) ?? clock.wallNow().addingTimeInterval(defaultRateLimitBackoffSeconds)
        return .failure(reason: "rate_limited", retryAfter: retryDate.timeIntervalSince1970)
    }
    // A Cloudflare challenge (VPN or datacenter networks) is a 403 that signing in again cannot clear. Only the
    // `cf-mitigated: challenge` header identifies it, as CodexBar does (`ClaudeWebAPIFetcher.swift:682-690` at
    // `cf828de7a`). Its "Just a moment" body match is left out: a false match would turn a real sign-out into a
    // network fault.
    if httpResponse.statusCode == 403,
       httpResponse.value(forHTTPHeaderField: "cf-mitigated")?
           .trimmingCharacters(in: .whitespacesAndNewlines)
           .caseInsensitiveCompare("challenge") == .orderedSame {
        return .failure(reason: "\(stageName)_cloudflare_challenge", retryAfter: nil)
    }
    // The status travels in the reason, so a 500 and a 503 stay apart; the reader maps 401 and 403 to sign-in.
    if httpResponse.statusCode != 200 {
        return .failure(reason: "\(stageName)_http_\(httpResponse.statusCode)", retryAfter: nil)
    }

    return .success(data)
}

private func auxiliarySkip(
    reading: ProviderReading,
    clock: HelperClock
) -> String? {
    guard let fiveHourWindow = reading.windows.first(where: { $0.id == ClaudeUsageDecoder.fiveHourWindowID }) else {
        return ClaudeFreeResetsDecoder.skippedNoWindowDetail
    }

    let now = clock.wallNow()
    // Claude's decoders always pass a reset. A window without one has no open boundary, the same as a closed one.
    guard let reset = fiveHourWindow.resetsAt, reset > now else {
        return ClaudeFreeResetsDecoder.skippedWindowAlreadyClosedDetail
    }
    guard reset.timeIntervalSince(now) > freeResetsWindowMarginSeconds else {
        return ClaudeFreeResetsDecoder.skippedWindowClosesWithinMinuteDetail
    }

    guard clock.continuousRemaining() >= freeResetsMinimumRemainingSeconds else {
        return ClaudeFreeResetsDecoder.skippedCollectionTimeShortDetail
    }

    return nil
}

private func auxiliaryDetail(
    reason: String,
    detail: String?,
    stage: String
) -> String {
    if reason == "rate_limited" {
        return "HTTP 429"
    } else if reason.hasPrefix("\(stage)_http_") {
        let statusSuffix = String(reason.dropFirst("\(stage)_http_".count))
        if statusSuffix.count == 3 && statusSuffix.allSatisfy({ ($0.asciiValue.map { (0x30...0x39).contains($0) }) ?? false }) {
            return "HTTP \(statusSuffix)"
        } else {
            return ClaudeFreeResetsDecoder.unexpectedErrorDetail
        }
    } else if reason == "\(stage)_cloudflare_challenge" {
        // The status line stays what it was before the challenge had its own reason.
        return "HTTP 403"
    } else if reason == "\(stage)_body_too_large" {
        return UsageHTTPTransportMechanics.bodyTooLargeDetail
    } else if reason == "\(stage)_transport" {
        return detail ?? ClaudeFreeResetsDecoder.unexpectedErrorDetail
    } else if reason == "\(stage)_route" {
        return ClaudeFreeResetsDecoder.requestRouteRejectedDetail
    } else if reason == "\(stage)_response" {
        return ClaudeFreeResetsDecoder.responseNotHTTPDetail
    } else {
        return ClaudeFreeResetsDecoder.unexpectedErrorDetail
    }
}

private func readFreeResets(
    reading: ProviderReading,
    orgID: String,
    session: URLSession,
    sessionKey: SecretString,
    clock: HelperClock
) async -> FreeResets {
    if let skip = auxiliarySkip(reading: reading, clock: clock) {
        return .unreadable(skip)
    }

    let urlString = "https://claude.ai/api/organizations/\(orgID)/usage?cedar_ember=1"
    guard let url = URL(string: urlString) else {
        return .unreadable(ClaudeFreeResetsDecoder.requestRouteRejectedDetail)
    }

    let policy = HTTPRoutePolicy(
        scheme: "https",
        host: "claude.ai",
        allowedPorts: nil,
        path: "/api/organizations/\(orgID)/usage",
        query: "cedar_ember=1",
        requireExactCanonicalString: urlString
    )

    let stageResult = await performStage(
        url: url,
        policy: policy,
        stageName: "free_resets",
        session: session,
        sessionKey: sessionKey,
        clock: clock
    )

    switch stageResult {
    case .success(let data):
        do {
            try UsageHTTPTransportMechanics.validateJSONDepth(data: data, maxDepth: 10)
        } catch let failure as ReadFailure where failure == .invalidPayload(UsageHTTPTransportMechanics.jsonDepthExceededDetail) {
            return .unreadable(ClaudeFreeResetsDecoder.invalidJSONTooDeepDetail)
        } catch {
            return .unreadable(ClaudeFreeResetsDecoder.invalidJSONDetail)
        }
        return ClaudeFreeResetsDecoder.decode(data, now: clock.wallNow())

    case .failure(let reason, _, let detail):
        return .unreadable(auxiliaryDetail(reason: reason, detail: detail, stage: "free_resets"))
    }
}

private func readPurchasedCredit(
    reading: ProviderReading,
    orgID: String,
    session: URLSession,
    sessionKey: SecretString,
    clock: HelperClock
) async -> PurchasedCredit {
    if let skip = auxiliarySkip(reading: reading, clock: clock) {
        return .unreadable(skip)
    }

    let urlString = "https://claude.ai/api/organizations/\(orgID)/prepaid/credits"
    guard let url = URL(string: urlString) else {
        return .unreadable(ClaudeFreeResetsDecoder.requestRouteRejectedDetail)
    }

    let policy = HTTPRoutePolicy(
        scheme: "https",
        host: "claude.ai",
        allowedPorts: nil,
        path: "/api/organizations/\(orgID)/prepaid/credits",
        query: nil,
        requireExactCanonicalString: urlString
    )

    let stageResult = await performStage(
        url: url,
        policy: policy,
        stageName: "purchased_credit",
        session: session,
        sessionKey: sessionKey,
        clock: clock
    )

    switch stageResult {
    case .success(let data):
        do {
            try UsageHTTPTransportMechanics.validateJSONDepth(data: data, maxDepth: 10)
        } catch let failure as ReadFailure where failure == .invalidPayload(UsageHTTPTransportMechanics.jsonDepthExceededDetail) {
            return .unreadable(ClaudeFreeResetsDecoder.invalidJSONTooDeepDetail)
        } catch {
            return .unreadable(ClaudeFreeResetsDecoder.invalidJSONDetail)
        }
        return ClaudePurchasedCreditDecoder.decode(data)

    case .failure(let reason, _, let detail):
        return .unreadable(auxiliaryDetail(reason: reason, detail: detail, stage: "purchased_credit"))
    }
}

public func dispatchHelperCLI(
    args: [String],
    cookiesPath: String = defaultClaudeCookiesPath(),
    currentTimeChromiumMicroseconds: Int64? = nil,
    queryFn: KeychainQueryFn = defaultKeychainQuery,
    getInteractionFn: GetInteractionFn = defaultGetInteraction,
    setInteractionFn: SetInteractionFn = defaultSetInteraction,
    symbolResolver: SymbolResolverFn = defaultSymbolResolver,
    handlerInstaller: HandlerInstallerFn = installDeadlineHandler,
    clock: HelperClock = .live(budgetSeconds: defaultTotalCollectionBudgetSeconds),
    sessionFactory: (@Sendable () -> URLSession)? = nil,
    alarm: @escaping HelperAlarmFn = { Darwin.alarm($0) },
    localCredentialObserved: (@Sendable () -> Void)? = nil,
    printOutput: (Data) -> Void = { data in
        var out = data
        out.append(0x0A)
        FileHandle.standardOutput.write(out)
    },
    printError: (String) -> Void = { fputs($0, stderr) }
) async -> Int32 {
    guard args.count == 2, args[1] == "--collect" else {
        printError("Usage: claude-desktop-helper --collect\n")
        return 2
    }

    func emitFailure(reason: String, retryAfter: Double? = nil, detail: String? = nil, sqliteCode: Int32? = nil) {
        var payload: [String: Any] = [
            "v": 2,
            "kind": "failure",
            "reason": reason
        ]
        if let sqliteCode = sqliteCode {
            payload["sqlite_code"] = Int(sqliteCode)
        }
        if let retryAfter = retryAfter {
            payload["retry_after_unix_seconds"] = retryAfter
        }
        if let detail = detail {
            payload["detail"] = detail
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
            printOutput(data)
        }
    }

    func emitSuccess(
        windows: [[String: Any]],
        cloudCredit: CloudCredit,
        freeResets: FreeResets,
        monthlySpend: MonthlySpend?,
        purchasedCredit: PurchasedCredit
    ) {
        var payload: [String: Any] = [
            "v": 2,
            "kind": "success",
            "windows": windows
        ]
        if case .granted(let limit, let remaining, let expiresAt, let locked) = cloudCredit {
            payload["cloud_credit"] = [
                "limit_dollars": limit,
                "remaining_dollars": remaining,
                "expires_unix_seconds": expiresAt.timeIntervalSince1970,
                "locked": locked
            ]
        }
        switch freeResets {
        case .available(let expiries):
            payload["free_resets"] = [
                "expiries_unix_seconds": expiries.map { $0.timeIntervalSince1970 }
            ]
        case .unreadable(let detail):
            payload["free_resets"] = [
                "unreadable": detail
            ]
        }
        if let monthlySpend {
            switch monthlySpend {
            case .on(let usedMinorUnits, let limitMinorUnits, let decimalPlaces, let currency):
                payload["monthly_spend"] = [
                    "used_minor_units": usedMinorUnits,
                    "limit_minor_units": limitMinorUnits,
                    "decimal_places": decimalPlaces,
                    "currency": currency
                ]
            case .off:
                payload["monthly_spend"] = [
                    "off": true
                ]
            }
        }
        switch purchasedCredit {
        case .balance(let minorUnits, let exponent, let currency):
            payload["purchased_credit"] = [
                "minor_units": minorUnits,
                "exponent": exponent,
                "currency": currency
            ]
        case .unreadable(let detail):
            payload["purchased_credit"] = [
                "unreadable": detail
            ]
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
            printOutput(data)
        }
    }

    let credentialCapture = CredentialCaptureHolder()

    // 1. Local access and store validation:
    // Disallow any network activity unless local credentials pass strict schema and signature checks.
    let localResult = validateLocalStore(
        cookiesPath: cookiesPath,
        currentTimeChromiumMicroseconds: currentTimeChromiumMicroseconds,
        queryFn: queryFn,
        getInteractionFn: getInteractionFn,
        setInteractionFn: setInteractionFn,
        symbolResolver: symbolResolver,
        handlerInstaller: handlerInstaller,
        validatedCredentialsCallback: { sessionKeyData, organizationData in
            if credentialCapture.capture(sessionKeyData: sessionKeyData, organizationData: organizationData) {
                localCredentialObserved?()
            }
        }
    )

    guard localResult.isSuccess else {
        if localResult.accessOutcome.token != "accessible" || localResult.accessOutcome.statusCode != 0 {
            emitFailure(reason: localResult.accessOutcome.token)
            return 1
        }
        if case .unavailable(let reason, let sqliteCode) = localResult.localOutcome {
            // The SQLite result code tells a busy database from one that cannot be opened. Before 12 Nov 2026 it
            // was dropped here, so every SQLite failure read the same in the log.
            emitFailure(reason: reason, sqliteCode: sqliteCode)
            return 1
        }
        emitFailure(reason: "missing_validated_credentials")
        return 1
    }

    guard let credentials = credentialCapture.get() else {
        emitFailure(reason: "missing_validated_credentials")
        return 1
    }

    // 2. Re-arm remaining total deadline alarm:
    // Bounded execution requirement: fail immediately before creating a session or arming
    // if fewer than 1.0 seconds remain of the 14-second total collection budget.
    let remainingBudget = clock.continuousRemaining()
    guard remainingBudget >= 1.0 else {
        emitFailure(reason: "collect_deadline")
        return 1
    }

    _ = alarm(UInt32(floor(remainingBudget)))
    defer { _ = alarm(0) }

    // 3. Ephemeral network session:
    // Session timeouts are bounded by remaining budget, up to 5.0 seconds per request.
    let session = sessionFactory?() ?? UsageHTTPTransportMechanics.makeEphemeralSession(
        requestTimeout: min(5.0, remainingBudget),
        resourceTimeout: min(5.0, remainingBudget)
    )
    defer { session.invalidateAndCancel() }

    // 4. Stage 1: GET /api/organizations
    guard clock.continuousRemaining() >= 1.0 else {
        emitFailure(reason: "collect_deadline")
        return 1
    }

    guard let orgURL = URL(string: "https://claude.ai/api/organizations") else {
        emitFailure(reason: "organizations_route")
        return 1
    }

    let orgPolicy = HTTPRoutePolicy(
        scheme: "https",
        host: "claude.ai",
        allowedPorts: [443],
        path: "/api/organizations",
        requireExactCanonicalString: "https://claude.ai/api/organizations"
    )

    let orgData: Data
    switch await performStage(
        url: orgURL,
        policy: orgPolicy,
        stageName: "organizations",
        session: session,
        sessionKey: credentials.sessionKey,
        clock: clock
    ) {
    case .success(let data):
        orgData = data
    case .failure(let reason, let retryAfter, let detail):
        emitFailure(reason: reason, retryAfter: retryAfter, detail: detail)
        return 1
    }

    // Parse and validate organizations array
    do {
        try UsageHTTPTransportMechanics.validateJSONDepth(data: orgData, maxDepth: 10)
    } catch {
        emitFailure(reason: "organizations_shape")
        return 1
    }

    guard let orgArray = try? JSONSerialization.jsonObject(with: orgData) as? [Any],
          !orgArray.isEmpty else {
        emitFailure(reason: "organizations_shape")
        return 1
    }

    var seenUUIDs = Set<String>()
    for item in orgArray {
        guard let dict = item as? [String: Any],
              let rawUUID = dict["uuid"] as? String,
              let canonical = canonicalUUIDPayload(Data(rawUUID.utf8)),
              let canonicalString = String(data: canonical, encoding: .utf8) else {
            emitFailure(reason: "organizations_shape")
            return 1
        }
        let (inserted, _) = seenUUIDs.insert(canonicalString)
        guard inserted else {
            emitFailure(reason: "organizations_shape")
            return 1
        }
    }

    // Single canonical spelling of the organization ID across membership check and usage URL
    let orgID = credentials.organizationID.reveal()
    guard seenUUIDs.contains(orgID) else {
        emitFailure(reason: "selected_org_not_member")
        return 1
    }

    // 5. Stage 2: GET /api/organizations/{orgID}/usage
    guard clock.continuousRemaining() >= 1.0 else {
        emitFailure(reason: "collect_deadline")
        return 1
    }

    guard let usageURL = URL(string: "https://claude.ai/api/organizations/\(orgID)/usage") else {
        emitFailure(reason: "usage_route")
        return 1
    }

    let usagePolicy = HTTPRoutePolicy(
        scheme: "https",
        host: "claude.ai",
        allowedPorts: [443],
        path: "/api/organizations/\(orgID)/usage",
        requireExactCanonicalString: "https://claude.ai/api/organizations/\(orgID)/usage"
    )

    let usageData: Data
    switch await performStage(
        url: usageURL,
        policy: usagePolicy,
        stageName: "usage",
        session: session,
        sessionKey: credentials.sessionKey,
        clock: clock
    ) {
    case .success(let data):
        usageData = data
    case .failure(let reason, let retryAfter, let detail):
        emitFailure(reason: reason, retryAfter: retryAfter, detail: detail)
        return 1
    }

    // Parse and validate usage reading
    do {
        try UsageHTTPTransportMechanics.validateJSONDepth(data: usageData, maxDepth: 10)
    } catch let failure as ReadFailure where failure == .invalidPayload(UsageHTTPTransportMechanics.jsonDepthExceededDetail) {
        emitFailure(reason: "usage_payload_too_deep")
        return 1
    } catch {
        emitFailure(reason: "usage_payload_invalid")
        return 1
    }

    let extraUsageReasonTable: [String: String] = [
        ClaudeUsageDecoder.duplicateKeyDetail: "usage_duplicate_key",
        ClaudeUsageDecoder.numberTooLongDetail: "usage_number_too_long",
        ClaudeUsageDecoder.extraUsageInvalidObjectDetail: "usage_extra_usage_invalid_object",
        ClaudeUsageDecoder.extraUsageInvalidEnabledDetail: "usage_extra_usage_invalid_enabled",
        ClaudeUsageDecoder.extraUsageInvalidCurrencyDetail: "usage_extra_usage_invalid_currency",
        ClaudeUsageDecoder.extraUsageInvalidScaleDetail: "usage_extra_usage_invalid_scale",
        ClaudeUsageDecoder.extraUsageInvalidLimitDetail: "usage_extra_usage_invalid_limit",
        ClaudeUsageDecoder.extraUsageInvalidUsedDetail: "usage_extra_usage_invalid_used"
    ]

    let reading: ProviderReading
    do {
        reading = try ClaudeUsageDecoder.decode(usageData)
    } catch let failure as ReadFailure where failure == .invalidPayload(ClaudeUsageDecoder.limitsInvalidDetail) {
        emitFailure(reason: "usage_limits_invalid")
        return 1
    } catch let failure as ReadFailure where failure == .invalidPayload(ClaudeUsageDecoder.scopedLimitInvalidDetail) {
        emitFailure(reason: "usage_scoped_limit_invalid")
        return 1
    } catch let failure as ReadFailure where failure == .invalidPayload(ClaudeUsageDecoder.cloudCreditInvalidDetail) {
        emitFailure(reason: "usage_cloud_credit_invalid")
        return 1
    } catch let failure as ReadFailure where failure == .unsupportedPayload(ClaudeUsageDecoder.scopedLimitCountDetail) {
        emitFailure(reason: "usage_scoped_limit_count")
        return 1
    } catch let failure as ReadFailure {
        if case .invalidPayload(let detail) = failure, let reason = extraUsageReasonTable[detail] {
            emitFailure(reason: reason)
            return 1
        }
        emitFailure(reason: "usage_payload_invalid")
        return 1
    } catch {
        emitFailure(reason: "usage_payload_invalid")
        return 1
    }

    guard (1...6).contains(reading.windows.count) else {
        emitFailure(reason: "usage_payload_invalid")
        return 1
    }

    var seenWindowIDs = Set<WindowID>()
    var windowPayloads: [[String: Any]] = []
    let subscriptionPoolID = ClaudeUsageDecoder.subscriptionPool.pool
    for window in reading.windows {
        let (inserted, _) = seenWindowIDs.insert(window.id)
        guard inserted else {
            emitFailure(reason: "usage_payload_invalid")
            return 1
        }
        guard window.used.used.isFinite,
              window.used.used >= 0.0,
              window.used.used <= 100.0,
              // Claude windows always carry a reset. One without is rejected like a non-finite one.
              let resetsAt = window.resetsAt,
              resetsAt.timeIntervalSince1970.isFinite,
              resetsAt.timeIntervalSinceReferenceDate.isFinite else {
            emitFailure(reason: "usage_payload_invalid")
            return 1
        }
        var dict: [String: Any] = [
            "id": window.id.rawValue,
            "reset_unix_seconds": resetsAt.timeIntervalSince1970,
            "used": window.used.used
        ]
        if window.pool != subscriptionPoolID {
            guard let poolInfo = reading.pools.first(where: { $0.pool == window.pool }) else {
                emitFailure(reason: "usage_payload_invalid")
                return 1
            }
            dict["pool_display_name"] = poolInfo.displayName
        }
        windowPayloads.append(dict)
    }

    let freeResets = await readFreeResets(
        reading: reading,
        orgID: orgID,
        session: session,
        sessionKey: credentials.sessionKey,
        clock: clock
    )

    let purchasedCredit = await readPurchasedCredit(
        reading: reading,
        orgID: orgID,
        session: session,
        sessionKey: credentials.sessionKey,
        clock: clock
    )

    guard clock.continuousRemaining() > 0.0 else {
        emitFailure(reason: "collect_deadline")
        return 1
    }

    emitSuccess(
        windows: windowPayloads,
        cloudCredit: reading.cloudCredit ?? .notGranted,
        freeResets: freeResets,
        monthlySpend: reading.monthlySpend,
        purchasedCredit: purchasedCredit
    )
    return 0
}
