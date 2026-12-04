import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

/// v1.3 Settings, slice 1, Task 6: every hint leads with what the user does, then what Quota Finch does by itself.
/// Only a rate limit and a timeout, where the user has nothing to do, start with "Quota Finch". Each string keeps
/// every fact the old one carried (the old text is in `scratch/v1.3-settings-2026-11-04/CODEMAP.md`, A.5).
@MainActor
final class FailureActionCopyTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!

    private func action(_ cause: ProviderFailureCause, _ provider: ProviderID, _ source: ClaudeSource? = nil) -> String {
        CoordinatorStatusItem.failureAction(cause: cause, provider: provider, claudeSource: source, timeZone: utc)
    }

    private func hint(_ reason: Unavailability, _ provider: ProviderID, _ source: ClaudeSource? = nil) -> String {
        CoordinatorStatusItem.unavailabilityHint(provider: provider, reason: reason, claudeSource: source)
    }

    func testFailureActionCases() {
        let until = Date(timeIntervalSince1970: 1_786_000_000) // 07:06 UTC
        XCTAssertEqual(action(.authenticationRequired(remedy: "Sign in with Claude Code"), .claude), "Sign in with Claude Code")
        XCTAssertEqual(action(.rateLimited(until: until), .codex),
                       "Quota Finch waits until 07:06, as Codex asked. It checks again after that.")
        XCTAssertEqual(action(.transport, .antigravity),
                       "Check that Antigravity is running. Quota Finch could not reach Antigravity and tries again by itself.")
        XCTAssertEqual(action(.transport, .codex),
                       "Check your network. Quota Finch could not reach Codex and tries again by itself.")
        XCTAssertEqual(action(.timedOut, .claude),
                       "Quota Finch tries again by itself. Claude did not answer in time.")
        XCTAssertEqual(action(.invalidPayload, .codex),
                       "Refresh. Codex answered in a shape Quota Finch does not understand. If it keeps happening, the provider's reply may have changed.")
        XCTAssertEqual(action(.unsupportedPayload, .codex), action(.invalidPayload, .codex))
        XCTAssertEqual(action(.unknown, .claude),
                       "Refresh. Something unexpected stopped the read, and the details are below.")
        XCTAssertEqual(action(.unavailable(.endpointNotFound), .codex), hint(.endpointNotFound, .codex))
    }

    func testUnavailabilityHintSubCases() {
        XCTAssertEqual(hint(.credentialMissing, .claude, .desktop), "Open Claude Desktop and sign in. Then refresh.")
        XCTAssertEqual(hint(.credentialMissing, .claude, .cli), "Check the Claude Code login keychain entry. Then refresh.")
        XCTAssertEqual(hint(.credentialMissing, .codex), "Check your Codex credentials. Then refresh.")
        XCTAssertEqual(hint(.credentialUnreadable, .codex),
                       "Refresh. Quota Finch could not read the Codex credentials. Sign in again only if it keeps happening.")
        XCTAssertEqual(hint(.providerNotRunning, .antigravity), "Start Antigravity, or install the agy CLI.")
        XCTAssertEqual(hint(.providerNotRunning, .codex), "Check that Codex is running. Then refresh.")
        XCTAssertEqual(hint(.endpointNotFound, .codex), "Refresh. The endpoint was not found.")
        XCTAssertEqual(hint(.authorizationNeededNotAsked, .claude, .desktop),
                       "Use Set up Claude Desktop in Settings → Providers → Claude. Keychain access for Claude Desktop is not authorised.")
        XCTAssertEqual(hint(.authorizationNeededNotAsked, .codex), "Refresh. Keychain access is not authorised.")
        XCTAssertEqual(hint(.providerBinaryMissing, .claude, .desktop),
                       "Reinstall Quota Finch. The Claude Desktop helper is missing from this build.")
        XCTAssertEqual(hint(.providerBinaryMissing, .claude, .cli), "Check that /usr/bin/security is installed on macOS.")
        XCTAssertEqual(hint(.providerBinaryMissing, .antigravity), "Install agy, or start Antigravity.")
        XCTAssertEqual(hint(.providerSpawnFailed("posix_spawn: 35"), .claude, .desktop),
                       "Refresh. Quota Finch could not start the Claude Desktop helper.")
        XCTAssertEqual(hint(.providerSpawnFailed("posix_spawn: 35"), .claude, .cli),
                       "Refresh, or check system resources. Quota Finch could not start the helper.")
        XCTAssertEqual(hint(.providerSpawnFailed("posix_spawn: 35"), .antigravity), "Check that agy runs from a terminal.")
        XCTAssertEqual(hint(.providerNotReady, .antigravity), "Refresh.")
        XCTAssertEqual(hint(.authorizationDeclined, .claude, .desktop), "Refresh. Keychain access was denied.")
    }

    /// The rule itself, over every string above: no semicolon, and only the two waits open with "Quota Finch".
    func testEveryHintLeadsWithTheUsersAction() {
        let until = Date(timeIntervalSince1970: 1_786_000_000)
        let waits = [action(.rateLimited(until: until), .codex), action(.timedOut, .claude)]
        var others = [ProviderFailureCause.transport, .invalidPayload, .unknown].flatMap { cause in
            [ProviderID.claude, .codex, .antigravity].map { action(cause, $0) }
        }
        let reasons: [Unavailability] = [.credentialMissing, .credentialUnreadable, .providerNotRunning, .endpointNotFound,
                                         .authorizationNeededNotAsked, .providerBinaryMissing, .providerSpawnFailed("posix_spawn: 35"),
                                         .providerNotReady, .authorizationDeclined]
        for reason in reasons {
            for (provider, source) in [(ProviderID.claude, ClaudeSource.desktop), (.claude, .cli), (.codex, nil), (.antigravity, nil)] {
                others.append(hint(reason, provider, source))
            }
        }
        for text in waits + others {
            XCTAssertFalse(text.contains(";"), text)
        }
        for text in waits { XCTAssertTrue(text.hasPrefix("Quota Finch"), text) }
        for text in others { XCTAssertFalse(text.hasPrefix("Quota Finch"), text) }
    }
}
