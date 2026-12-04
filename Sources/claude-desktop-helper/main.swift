import Darwin
import Foundation
import UsageBarClaudeDesktopHelperSupport

let args = CommandLine.arguments
switch args.count == 2 ? args[1] : nil {
case "--collect":
    exit(await dispatchHelperCLI(args: args))
case "--authorize":
    // One interactive Keychain query with the 180 s alarm; prints "<token> <status>"; exit 0 only on
    // accessible. `--check` is deliberately not routed: silent access is what `--collect` already
    // proves, and a third mode is surface nobody asked for.
    exit(dispatchAccessCLI(args: args))
default:
    fputs("Usage: claude-desktop-helper --collect | --authorize\n", stderr)
    exit(2)
}
