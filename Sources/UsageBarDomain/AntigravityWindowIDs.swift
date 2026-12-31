/// Every window id the Antigravity decoder can emit. It lives in the domain so that `ProviderSnapshot` can check a
/// stored untouched window against the same list the decoder accepts, and the two cannot drift apart.
public enum AntigravityWindowIDs {
    public static let base: Set<String> = [
        "antigravity.gemini-5h",
        "antigravity.gemini-weekly",
        "antigravity.3p-5h",
        "antigravity.3p-weekly"
    ]
    /// What an account on the free plan sent (plan 2026-12-31-antigravity-weekly-only.md). One account, so not proof of
    /// what every free account sends. A subset of `base`, so `all` already covers it.
    public static let geminiWeeklyOnly: Set<String> = ["antigravity.gemini-weekly"]
    /// What one Google AI Plus account is reported to send (VladiKogan/UsageAI PR 28, 5 Nov 2026). Not seen here.
    /// Also a subset of `base`.
    public static let bothWeeklyOnly: Set<String> = [
        "antigravity.gemini-weekly",
        "antigravity.3p-weekly"
    ]
    /// "Gemini 4 Argon" sends a weekly window only (first seen 2026-10-15T22:49:02Z).
    public static let argonWeekly = "antigravity.gemini-argon-wtu-weekly"
    public static let all: Set<String> = base.union([argonWeekly])
}
