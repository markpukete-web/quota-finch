public enum ClaudeSource: String, CaseIterable, Sendable {
    case cli = "claude.oauth.usage"
    case desktop = "claude.desktop.usage"

    public var displayName: String {
        switch self {
        case .cli: return "Claude Code CLI"
        case .desktop: return "Claude Desktop"
        }
    }
}
