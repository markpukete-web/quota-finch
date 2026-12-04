import Foundation

public enum RuntimeLaunchDecision: Equatable, Sendable {
    case runApp
    case refuse(message: String, code: Int32)
    case unregisterLoginItem
}

public enum RuntimeLaunch {
    private static let removedFlags = [
        "--selftest-loop",
        "--fetch-now",
        "--refresh-now",
    ]
    private static let removedEnvironment = ["CUB_FORCE_EXPIRED"]

    public static func registerLaunchDefaults(into defaults: UserDefaults) {
        // Mark found the default delay laggy on 22 Sep 2026. The NSInitialToolTipDelay key is
        // long-standing but undocumented and a future macOS may ignore it (the tooltip then returns
        // to the system delay). `register` is deliberate so nothing persists into the app's defaults
        // domain. 300 ms is a preference to validate live, not observed timing.
        defaults.register(defaults: [
            "NSInitialToolTipDelay": 300
        ])
    }

    public static func decide(arguments: [String], environment: [String: String] = [:]) -> RuntimeLaunchDecision {
        let supplied = Array(arguments.dropFirst())

        for flag in supplied where removedFlags.contains(flag) {
            return .refuse(
                message: """
                \(flag) was removed. It drove the real keychain and the live token \
                endpoint, and rotated a real refresh token on every run.

                Run the isolated tests instead:  swift test
                """,
                code: 2
            )
        }

        for name in removedEnvironment where environment[name] != nil {
            return .refuse(
                message: """
                \(name) was removed. It forced the live renewal path against real \
                credentials.

                Run the isolated tests instead:  swift test
                """,
                code: 2
            )
        }

        if supplied == ["--unregister-login-item"] {
            return .unregisterLoginItem
        }

        if supplied.contains("--unregister-login-item") {
            return .refuse(
                message: "--unregister-login-item must be the only argument.",
                code: 2
            )
        }

        guard supplied.isEmpty else {
            let first = supplied[0]
            return .refuse(
                message: "unknown argument \(first). Supported: no arguments to run the menu bar agent, or --unregister-login-item on its own.",
                code: 2
            )
        }

        return .runApp
    }
}
