import AppKit

@MainActor
final class CommandWClosingWindow: NSWindow {
    // The app runs as an accessory (`NSApplication.setActivationPolicy(.accessory)`) and installs
    // no main menu, so ⌘W has no standard "Close" menu item to reach via `NSApplication.sendEvent`.
    // Observed 2026-09-21 through computer use on the installed app: ⌘W did nothing and left the
    // window open (`scratch/native-acceptance-2026-09-21/`, `CODEX-CUA-REPORT.md` §A3). Installing an
    // app-wide main menu was rejected because it mutates menu routing globally across all windows
    // and cannot be proven in a headless test where the test process is inactive.
    // Caps Lock arrives as a flag, but AppKit still reports the character as "w" (measured
    // 2026-09-21, `scratch/about-cmd-w-2026-09-21/lead-mutation-4b-harness-check.log`), so only the
    // flag needs stripping; lowercasing the character is unprovable and was removed.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad]) == .command,
           event.charactersIgnoringModifiers == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
