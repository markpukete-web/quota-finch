import Foundation

/// Identifies which underlying source responded when a provider is backed by multiple sources.
public struct RespondingSource: Hashable, Sendable, Codable {
    public let id: SourceID
    public let displayName: String

    public init(id: SourceID, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

/// A provider's prepaid credit position as the response stated it. `balance` keeps the server's decimal string
/// untouched; display rounds whole credits up, as the Codex app does (found 7 Oct 2026). For example, "514.4048152500"
/// shows as 515.
public enum CreditBalance: Hashable, Sendable, Codable {
    case balance(String)
    case notReported
    case unlimited
    /// Not `none`: inside `CreditBalance?` an unqualified `.none` is `Optional.none`, so the state would vanish
    /// as nil with every test green (Fable plan review P1-1, measured 7 Oct 2026).
    case noCredits

    /// The only balance strings accepted: ASCII `[0-9]+(\.[0-9]+)?`, 1-32 bytes. No sign, exponent, space or suffix.
    /// `Decimal(string:)` is lenient ("12abc" → 12, "0x10" → 0, measured 8 Oct 2026), so it must never see a string
    /// that has not passed this. The network decoder and the snapshot decoder both call it, so a live balance and a
    /// cached one meet the same rule (Codex P1 on PR #7).
    public static func isValidBalance(_ string: String) -> Bool {
        let utf8 = string.utf8
        guard !utf8.isEmpty, utf8.count <= 32 else { return false }
        var seenDot = false
        var digitsBeforeDot = 0
        var digitsAfterDot = 0
        for byte in utf8 {
            if byte >= 0x30 && byte <= 0x39 {
                if seenDot {
                    digitsAfterDot += 1
                } else {
                    digitsBeforeDot += 1
                }
            } else if byte == 0x2E && !seenDot {
                seenDot = true
            } else {
                return false
            }
        }
        if digitsBeforeDot == 0 { return false }
        if seenDot && digitsAfterDot == 0 { return false }
        return true
    }
}

/// Free usage resets a provider listed as available, as one read saw them (Codex, 8 Oct 2026: one "Full reset
/// (Weekly + 5 hr)" expiring 30 days after its grant). These are reset grants, not prepaid credits. Its own
/// outcome: a failed resets response does not withdraw the quota numbers read with it (MULTI-PROVIDER-DESIGN.md:645).
public enum FreeResets: Hashable, Sendable, Codable {
    /// The expiry of every reset the provider listed as available, in the order it listed them. Display filters
    /// out expiries at or before now and sorts the rest, because a cached value has no order guarantee.
    case available(expiries: [Date])
    /// The resets request failed, was skipped, or its response was rejected. The detail says which, for Settings.
    case unreadable(String)
}

/// Claude cloud session credit, read from iguana_necktie in the usage response.
/// One-off grant, expiring at a fixed moment; spendable across sessions.
///
/// `.notGranted` records that the provider responded successfully but the credit object
/// was null or absent (distinct from `nil`, which means a provider reading or legacy snapshot
/// without credit support). It is named `notGranted` rather than `none` to prevent pattern-matching
/// collisions with `Optional.none`.
public enum CloudCredit: Hashable, Sendable, Codable {
    case granted(limitDollars: Double, remainingDollars: Double, expiresAt: Date, locked: Bool)
    case notGranted

    public var isValid: Bool {
        switch self {
        case .granted(let limit, let remaining, _, _):
            return limit.isFinite
                && remaining.isFinite
                && limit > 0
                && limit <= 1_000_000
                && remaining >= 0
                && remaining <= limit
        case .notGranted:
            return true
        }
    }
}

/// Claude monthly extra usage spend, read from `extra_usage` in the plain usage response.
///
/// `.off` records that extra usage is disabled for the account (`is_enabled: false`).
/// Distinct from `nil`, which means a provider reading or legacy snapshot without extra-usage support.
public enum MonthlySpend: Hashable, Sendable, Codable {
    case on(usedMinorUnits: Int, limitMinorUnits: Int, decimalPlaces: Int, currency: String)
    case off

    public var isValid: Bool {
        switch self {
        case .on(let usedMinorUnits, let limitMinorUnits, let decimalPlaces, let currency):
            return usedMinorUnits >= 0
                && usedMinorUnits <= 1_000_000_000
                && limitMinorUnits >= 0
                && limitMinorUnits <= 1_000_000_000
                && decimalPlaces >= 0
                && decimalPlaces <= 4
                && currency.count == 3
                && currency.allSatisfy { $0.isASCII && $0.isUppercase }
        case .off:
            return true
        }
    }
}

/// Claude purchased prepaid credits, read from `GET /api/organizations/<org>/prepaid/credits`.
///
/// `.unreadable` records that the balance request failed, skipped or could not be parsed,
/// preserving the skip reason or failure detail.
/// Distinct from `nil`, which means a provider reading or legacy snapshot without purchased credit support.
/// Not reused from `CreditBalance`, which is a unitless count for Codex.
public enum PurchasedCredit: Hashable, Sendable, Codable {
    case balance(minorUnits: Int, exponent: Int, currency: String)
    case unreadable(String)

    public var isValid: Bool {
        switch self {
        case .balance(let minorUnits, let exponent, let currency):
            return minorUnits >= 0
                && minorUnits <= 1_000_000_000
                && exponent >= 0
                && exponent <= 4
                && currency.count == 3
                && currency.allSatisfy { $0.isASCII && $0.isUppercase }
        case .unreadable:
            return true
        }
    }
}

/// What a reader returns: only what the reader observed.
public struct ProviderReading: Hashable, Sendable, Codable {
    public let windows: [UsageWindow]
    public let pools: [QuotaPoolInfo]
    public let respondingSource: RespondingSource?
    public let credits: CreditBalance?
    public let freeResets: FreeResets?
    public let cloudCredit: CloudCredit?
    public let monthlySpend: MonthlySpend?
    public let purchasedCredit: PurchasedCredit?
    /// Limits the source named but marked unavailable. nil when there are none, never empty.
    public let withheld: [WithheldWindow]?

    public init(
        windows: [UsageWindow],
        pools: [QuotaPoolInfo],
        respondingSource: RespondingSource? = nil,
        credits: CreditBalance? = nil,
        freeResets: FreeResets? = nil,
        cloudCredit: CloudCredit? = nil,
        monthlySpend: MonthlySpend? = nil,
        purchasedCredit: PurchasedCredit? = nil,
        withheld: [WithheldWindow]? = nil
    ) {
        self.windows = windows
        self.pools = pools
        self.respondingSource = respondingSource
        self.credits = credits
        self.freeResets = freeResets
        self.cloudCredit = cloudCredit
        self.monthlySpend = monthlySpend
        self.purchasedCredit = purchasedCredit
        self.withheld = withheld
    }
}

/// What the coordinator stores. Provider, source and read time are stamped from
/// the registered descriptor and the injected clock, never from the adapter — so
/// a Claude reader cannot claim to be Codex, and no adapter can stamp a future
/// `readAt` that keeps stale data eligible for ever.
public struct ProviderSnapshot: Hashable, Sendable, Codable {
    public let provider: ProviderID
    public let windows: [UsageWindow]
    public let pools: [QuotaPoolInfo]
    public let source: SourceID
    public let sourceDisplayName: String
    public let readAt: Date
    public let credits: CreditBalance?
    public let freeResets: FreeResets?
    public let cloudCredit: CloudCredit?
    public let monthlySpend: MonthlySpend?
    public let purchasedCredit: PurchasedCredit?
    /// Limits the source named but marked unavailable. nil when there are none, never empty.
    public let withheld: [WithheldWindow]?

    private enum CodingKeys: String, CodingKey {
        case provider
        case windows
        case pools
        case source
        case sourceDisplayName
        case readAt
        case credits
        case freeResets
        case cloudCredit
        case monthlySpend
        case purchasedCredit
        case withheld
    }

    /// Every pool the source reported a limit in, whether or not it gave a number.
    public var reportedPools: Set<QuotaPool> {
        Set(windows.map(\.pool)).union((withheld ?? []).map(\.pool))
    }

    public init(
        provider: ProviderID,
        reading: ProviderReading,
        source: SourceID,
        sourceDisplayName: String,
        readAt: Date
    ) {
        self.provider = provider
        self.windows = reading.windows
        self.pools = reading.pools
        self.source = source
        self.sourceDisplayName = sourceDisplayName
        self.readAt = readAt
        self.credits = reading.credits
        self.freeResets = reading.freeResets
        self.cloudCredit = reading.cloudCredit
        self.monthlySpend = reading.monthlySpend
        self.purchasedCredit = reading.purchasedCredit
        self.withheld = reading.withheld
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let provider = try container.decode(ProviderID.self, forKey: .provider)
        let windows = try container.decode([UsageWindow].self, forKey: .windows)
        let pools = try container.decode([QuotaPoolInfo].self, forKey: .pools)
        let source = try container.decode(SourceID.self, forKey: .source)
        let sourceDisplayName = try container.decode(String.self, forKey: .sourceDisplayName)
        let readAt = try container.decode(Date.self, forKey: .readAt)
        let credits = try container.decodeIfPresent(CreditBalance.self, forKey: .credits)
        let freeResets = try container.decodeIfPresent(FreeResets.self, forKey: .freeResets)
        let cloudCredit = try container.decodeIfPresent(CloudCredit.self, forKey: .cloudCredit)
        let monthlySpend = try container.decodeIfPresent(MonthlySpend.self, forKey: .monthlySpend)
        let purchasedCredit = try container.decodeIfPresent(PurchasedCredit.self, forKey: .purchasedCredit)
        let withheld = try container.decodeIfPresent([WithheldWindow].self, forKey: .withheld)

        var seen = Set<WindowID>()
        for window in windows {
            if !seen.insert(window.id).inserted {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: container.codingPath + [CodingKeys.windows],
                        debugDescription: "Duplicate window ID '\(window.id.rawValue)' in snapshot for provider \(provider.rawValue)"
                    )
                )
            }
            // Only Antigravity reports untouched windows with no reset (since 24 Nov 2026). A Claude or Codex window
            // without one is corrupt stored data, as it was before, not an untouched window.
            if window.resetsAt == nil && provider != .antigravity {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: container.codingPath + [CodingKeys.windows],
                        debugDescription: "Window \(window.id.rawValue) has no resetsAt, which only Antigravity may store (provider \(provider.rawValue))"
                    )
                )
            }
            // The Antigravity decoder builds every id as "antigravity.<pool>-<5h|weekly>", and only from
            // `AntigravityWindowIDs.all`. A stored untouched window whose id is outside that set, or does not match its
            // own pool and period, was not written by it (Codex code review and re-review, 25 Nov 2026).
            if window.resetsAt == nil {
                let token = window.period == .session ? "5h" : "weekly"
                let expected = "antigravity.\(window.pool.rawValue)-\(token)"
                guard AntigravityWindowIDs.all.contains(window.id.rawValue) else {
                    throw DecodingError.dataCorrupted(
                        DecodingError.Context(
                            codingPath: container.codingPath + [CodingKeys.windows],
                            debugDescription: "Window \(window.id.rawValue) has no resetsAt but is not a window Antigravity sends"
                        )
                    )
                }
                guard window.id.rawValue == expected else {
                    throw DecodingError.dataCorrupted(
                        DecodingError.Context(
                            codingPath: container.codingPath + [CodingKeys.windows],
                            debugDescription: "Window \(window.id.rawValue) has no resetsAt but its id is not \(expected)"
                        )
                    )
                }
            }
        }

        if let withheld, let problem = Self.withheldProblem(withheld, provider: provider, windows: windows) {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath + [CodingKeys.withheld],
                    debugDescription: problem
                )
            )
        }

        if case .balance(let raw) = credits, !CreditBalance.isValidBalance(raw) {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath + [CodingKeys.credits],
                    debugDescription: "Invalid credits.balance in snapshot for provider \(provider.rawValue)"
                )
            )
        }

        if let cloudCredit, !cloudCredit.isValid {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath + [CodingKeys.cloudCredit],
                    debugDescription: "Invalid cloudCredit in snapshot for provider \(provider.rawValue)"
                )
            )
        }

        if let monthlySpend, !monthlySpend.isValid {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath + [CodingKeys.monthlySpend],
                    debugDescription: "Invalid monthlySpend in snapshot for provider \(provider.rawValue)"
                )
            )
        }

        if let purchasedCredit, !purchasedCredit.isValid {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath + [CodingKeys.purchasedCredit],
                    debugDescription: "Invalid purchasedCredit in snapshot for provider \(provider.rawValue)"
                )
            )
        }

        self.provider = provider
        self.windows = windows
        self.pools = pools
        self.source = source
        self.sourceDisplayName = sourceDisplayName
        self.readAt = readAt
        self.credits = credits
        self.freeResets = freeResets
        self.cloudCredit = cloudCredit
        self.monthlySpend = monthlySpend
        self.purchasedCredit = purchasedCredit
        self.withheld = withheld
    }

    /// Why a stored list of withheld limits is not one the Antigravity decoder could have written, or nil. Each rule has
    /// its own message, so a corrupt file says which part was wrong.
    private static func withheldProblem(
        _ withheld: [WithheldWindow],
        provider: ProviderID,
        windows: [UsageWindow]
    ) -> String? {
        guard !withheld.isEmpty else { return "Withheld list is empty" }
        guard provider == .antigravity else {
            return "Only Antigravity may store withheld limits (provider \(provider.rawValue))"
        }
        var seen = Set<WindowID>()
        for limit in withheld {
            let id = limit.id.rawValue
            guard AntigravityWindowIDs.all.contains(id) else {
                return "Withheld limit \(id) is not a window Antigravity sends"
            }
            let expected = "antigravity.\(limit.pool.rawValue)-\(limit.period == .session ? "5h" : "weekly")"
            guard id == expected else { return "Withheld limit \(id) should have the id \(expected)" }
            guard seen.insert(limit.id).inserted else { return "Duplicate withheld limit \(id)" }
            // History finds a window by its ID and the card by its pool and period, so neither may match.
            guard !windows.contains(where: { $0.id == limit.id }) else {
                return "Withheld limit \(id) shares its ID with a window that has a number"
            }
            guard !windows.contains(where: { $0.pool == limit.pool && $0.period == limit.period }) else {
                return "Withheld limit \(id) also has a number"
            }
            // This also rejects the reason on a weekly limit: the weekly window it needs would share its pool and period.
            if limit.reason == .weeklyLimitReached {
                // The period needs no check: a session window here would share this limit's ID, or its pool and period.
                let weekly = windows.first {
                    $0.id.rawValue == "antigravity.\(limit.pool.rawValue)-weekly" && $0.pool == limit.pool
                }
                guard let weekly else { return "Withheld limit \(id) blames a weekly limit that is not in the reading" }
                guard weekly.used.used == 100.0 else {
                    return "Withheld limit \(id) blames a weekly limit that is not used up"
                }
            }
        }
        return nil
    }
}
