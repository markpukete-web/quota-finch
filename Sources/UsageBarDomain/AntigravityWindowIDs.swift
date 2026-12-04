/// Every window id the Antigravity decoder can emit. It lives in the domain so that `ProviderSnapshot` can check a
/// stored untouched window against the same list the decoder accepts, and the two cannot drift apart.
public enum AntigravityWindowIDs {
    public static let base: Set<String> = [
        "antigravity.gemini-5h",
        "antigravity.gemini-weekly",
        "antigravity.3p-5h",
        "antigravity.3p-weekly"
    ]
    /// "Gemini 4 Argon" sends a weekly window only (first seen 2026-10-15T22:49:02Z).
    public static let argonWeekly = "antigravity.gemini-argon-wtu-weekly"
    public static let all: Set<String> = base.union([argonWeekly])
}
