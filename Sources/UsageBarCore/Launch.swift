import Foundation

/// Decides what an invocation should do, separated from `main.swift` so it can be
/// tested.
///
/// # Why this exists
///
/// The live diagnostic hooks (`--selftest-loop`, `--fetch-now`, `--refresh-now`,
/// `CUB_FORCE_EXPIRED`) were removed because they drove the real keychain and the
/// real token endpoint, and one of them rotated a live refresh token on every run
/// while asserting nothing.
///
/// Removing them silently was its own hazard: an unrecognised argument simply fell
/// through and launched the normal GUI agent. Anyone following the old README would
/// believe they had run an isolated test while actually starting the live app —
/// reading credentials and talking to the network. Removed flags are now refused
/// loudly, and so is anything unrecognised.
public enum Launch {
    public enum Decision: Equatable {
        case renderPreview(path: String)
        case renderProbe(directory: String)
        case interactiveProbe
        /// Puts the real menu bar item on the bar in each named icon state for a few seconds (icon attention plan
        /// 2026-12-12, Task 4b). Build-only: the app parses its arguments with `RuntimeLaunch`, not here.
        case statusItemProbe(seconds: Double, states: [String])
        case runApp
        case refuse(message: String, code: Int32)
    }

    static let removedFlags = ["--selftest-loop", "--fetch-now", "--refresh-now"]
    static let removedEnvironment = ["CUB_FORCE_EXPIRED"]
    static let knownFlags = ["--render-preview", "--render-probe", "--interactive-probe", "--status-item-probe"]

    public static func decide(arguments: [String], environment: [String: String] = [:]) -> Decision {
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

        if supplied.contains("--interactive-probe") {
            guard supplied.count == 1 else {
                return .refuse(message: "--interactive-probe accepts no extra arguments", code: 2)
            }
            return .interactiveProbe
        }

        if let index = supplied.firstIndex(of: "--render-preview") {
            guard index + 1 < supplied.count else {
                return .refuse(message: "--render-preview needs an output path", code: 2)
            }
            return .renderPreview(path: supplied[index + 1])
        }

        if supplied.contains("--status-item-probe") {
            // Exactly this shape. The probe prints its frames at 1 s and clicks at half time, so under 4 s it can quit
            // before it has shown anything (Codex stage review C10).
            let usage = "--status-item-probe takes exactly <seconds, 4 to 120> <plain|low|exhausted|dimmed[,...]>"
            guard supplied.count == 3, supplied[0] == "--status-item-probe",
                  let seconds = Double(supplied[1]), seconds >= 4, seconds <= 120 else {
                return .refuse(message: usage, code: 2)
            }
            let states = supplied[2].split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            let known: Set<String> = ["plain", "low", "exhausted", "dimmed"]
            guard !states.isEmpty, states.allSatisfy(known.contains) else {
                return .refuse(message: usage, code: 2)
            }
            return .statusItemProbe(seconds: seconds, states: states)
        }

        if let index = supplied.firstIndex(of: "--render-probe") {
            guard index + 1 < supplied.count else {
                return .refuse(message: "--render-probe needs an output directory", code: 2)
            }
            return .renderProbe(directory: supplied[index + 1])
        }

        // Anything unrecognised is refused rather than silently starting the agent.
        var index = 0
        while index < supplied.count {
            let argument = supplied[index]
            guard knownFlags.contains(argument) else {
                return .refuse(
                    message: "unknown argument \(argument). Supported: \(knownFlags.joined(separator: ", ")), or no arguments to run the menu bar agent.",
                    code: 2
                )
            }
            index += 2
        }

        return .runApp
    }
}
