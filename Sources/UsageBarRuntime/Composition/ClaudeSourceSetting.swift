import Foundation
import UsageBarProviders

public enum ClaudeSourceSetting {
    public static let key = "settings.claudeSource"

    /// Three outcomes stay distinguishable: a test can tell "never set" from "set to garbage".
    public enum Read: Equatable, Sendable {
        case absent
        case recognised(ClaudeSource)
        case unrecognised   // present but wrong type or not a known raw value

        public var effective: ClaudeSource {
            if case .recognised(let s) = self { return s }
            return .cli
        }
    }

    public static func read(_ defaults: UserDefaults) -> Read {
        guard defaults.object(forKey: key) != nil else { return .absent }
        guard let raw = defaults.string(forKey: key), let source = ClaudeSource(rawValue: raw) else {
            return .unrecognised
        }
        return .recognised(source)
    }

    /// Composition entry: the only place the unrecognised case is logged.
    public static func resolve(_ defaults: UserDefaults, diagnostics: any RuntimeDiagnostics) -> ClaudeSource {
        let read = read(defaults)
        if read == .unrecognised {
            diagnostics.logInfo("Claude source setting has an unrecognised value; using Claude Code CLI")
        }
        return read.effective
    }

    public static func write(_ source: ClaudeSource, to defaults: UserDefaults) {
        defaults.set(source.rawValue, forKey: key)
    }
}
