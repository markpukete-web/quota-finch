import Foundation
import XCTest
import UsageBarDomain
import UsageBarProviders
@testable import UsageBarRuntime

private final class FakeHelperResolver: ClaudeDesktopHelperResolving, Sendable {
    let resolvedURL: URL
    let shouldThrow: Error?

    init(
        resolvedURL: URL = URL(fileURLWithPath: "/Applications/Quota Finch.app/Contents/Helpers/ClaudeDesktopHelper.app/Contents/MacOS/claude-desktop-helper"),
        shouldThrow: Error? = nil
    ) {
        self.resolvedURL = resolvedURL
        self.shouldThrow = shouldThrow
    }

    func resolveHelperExecutable() throws -> URL {
        if let shouldThrow {
            throw shouldThrow
        }
        return resolvedURL
    }
}

@MainActor
final class ClaudeDesktopSetupTests: XCTestCase {

    // Test 1: Exact invocation: recorded URL is the resolver's URL, arguments ["--authorize"], timeout 190, call count 1.
    func testExactInvocationArgumentsAndTimeout() async throws {
        let expectedURL = URL(fileURLWithPath: "/tmp/fake-helper")
        let resolver = FakeHelperResolver(resolvedURL: expectedURL)
        let runner = RecordingSecurityRunner()
        runner.stubbedOutput = SecurityExecutionOutput(
            termination: .exit(0),
            stdoutData: Data("accessible 0\n".utf8),
            stderr: ""
        )

        let setup = ClaudeDesktopSetup(resolver: resolver, runner: runner)
        let outcome = try await setup.authorize()

        XCTAssertEqual(outcome, .accessible)
        XCTAssertEqual(runner.callCount, 1)
        XCTAssertEqual(runner.recordedURL, expectedURL)
        XCTAssertEqual(runner.recordedArgs, ["--authorize"])
        XCTAssertEqual(runner.recordedTimeout, 190)
    }

    // Test 2: Each of the eight failure tokens with exit(1), and accessible 0 with exit(0).
    func testRecognisedTokensAndExits() {
        let cases: [(String, Int32, ClaudeDesktopSetupOutcome)] = [
            ("accessible 0\n", 0, .accessible),
            ("missing -25300\n", 1, .missing),
            ("permission-required -25293\n", 1, .permissionRequired),
            ("declined -128\n", 1, .declined),
            ("invalid-data 0\n", 1, .invalidData),
            ("interaction-control-failed -25291\n", 1, .interactionControlFailed),
            ("interaction-restore-failed -25292\n", 1, .interactionRestoreFailed),
            ("other -999\n", 1, .other)
        ]

        for (stdoutStr, exitCode, expectedOutcome) in cases {
            XCTContext.runActivity(named: "Token \(expectedOutcome)") { _ in
                let output = SecurityExecutionOutput(
                    termination: .exit(exitCode),
                    stdoutData: Data(stdoutStr.utf8),
                    stderr: ""
                )
                let outcome = ClaudeDesktopSetup.decode(output)
                XCTAssertEqual(outcome, expectedOutcome)
            }
        }
    }

    // Test 3: .exit(124) with empty stdout -> .helperTimedOut; .exit(124) with accessible 0\n -> still .helperTimedOut.
    func testExit124YieldsHelperTimedOutRegardlessOfStdout() {
        let emptyOutput = SecurityExecutionOutput(
            termination: .exit(124),
            stdoutData: Data(),
            stderr: ""
        )
        XCTAssertEqual(ClaudeDesktopSetup.decode(emptyOutput), .helperTimedOut)

        let lateOutput = SecurityExecutionOutput(
            termination: .exit(124),
            stdoutData: Data("accessible 0\n".utf8),
            stderr: ""
        )
        XCTAssertEqual(ClaudeDesktopSetup.decode(lateOutput), .helperTimedOut)
    }

    // Test 4: Every contradictory tuple -> .protocolFailure.
    func testContradictoryTuplesYieldProtocolFailure() {
        struct ContradictoryCase {
            let name: String
            let termination: ProcessTermination
            let stdout: String
            let stderr: String
            let expected: ClaudeDesktopSetupOutcome
        }

        let cases: [ContradictoryCase] = [
            ContradictoryCase(name: "accessible 0 with exit 1", termination: .exit(1), stdout: "accessible 0\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "accessible 0 with signal 9", termination: .unhandledSignal(9), stdout: "accessible 0\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "accessible -25300 with exit 0", termination: .exit(0), stdout: "accessible -25300\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "declined 0 with exit 0", termination: .exit(0), stdout: "declined 0\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "declined 0 with exit 1", termination: .exit(1), stdout: "declined 0\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "accessible 0 with nonempty stderr", termination: .exit(0), stdout: "accessible 0\n", stderr: "error: unexpected", expected: .protocolFailure),
            ContradictoryCase(name: "accessible 0 with no newline", termination: .exit(0), stdout: "accessible 0", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "accessible 0 with two newlines", termination: .exit(0), stdout: "accessible 0\n\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "accessible alone with newline", termination: .exit(0), stdout: "accessible\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "accessible with non-integer status", termination: .exit(0), stdout: "accessible x\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "bogus token 0", termination: .exit(0), stdout: "bogus 0\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "empty stdout with exit 1", termination: .exit(1), stdout: "", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "three parts: accessible 0 extra", termination: .exit(0), stdout: "accessible 0 extra\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "invalid-data with status 0 accepted", termination: .exit(1), stdout: "invalid-data 0\n", stderr: "", expected: .invalidData),
            ContradictoryCase(name: "invalid-data with status -25300 rejected", termination: .exit(1), stdout: "invalid-data -25300\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "declined -25300 with exit 1", termination: .exit(1), stdout: "declined -25300\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "missing -128 with exit 1", termination: .exit(1), stdout: "missing -128\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "permission-required -128 with exit 1", termination: .exit(1), stdout: "permission-required -128\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "other -25300 with exit 1", termination: .exit(1), stdout: "other -25300\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "other -128 with exit 1", termination: .exit(1), stdout: "other -128\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "suppression-unavailable 0 with exit 1", termination: .exit(1), stdout: "suppression-unavailable 0\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "accessible +0 with exit 0", termination: .exit(0), stdout: "accessible +0\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "accessible -0 with exit 0", termination: .exit(0), stdout: "accessible -0\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "accessible 00 with exit 0", termination: .exit(0), stdout: "accessible 00\n", stderr: "", expected: .protocolFailure),
            ContradictoryCase(name: "canonical control: permission-required -25308 with exit 1", termination: .exit(1), stdout: "permission-required -25308\n", stderr: "", expected: .permissionRequired),
            ContradictoryCase(name: "canonical control: other -25291 with exit 1", termination: .exit(1), stdout: "other -25291\n", stderr: "", expected: .other)
        ]

        for tc in cases {
            XCTContext.runActivity(named: tc.name) { _ in
                let output = SecurityExecutionOutput(
                    termination: tc.termination,
                    stdoutData: Data(tc.stdout.utf8),
                    stderr: tc.stderr
                )
                let outcome = ClaudeDesktopSetup.decode(output)
                XCTAssertEqual(outcome, tc.expected, "Failed on tuple case: \(tc.name)")
            }
        }
    }

    // Test 5: Resolver throws -> propagates unchanged, runner call count 0.
    func testResolverErrorPropagatesUnchangedAndDoesNotRun() async {
        let expectedFailure = ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_identity_outer_invalid"))
        let resolver = FakeHelperResolver(shouldThrow: expectedFailure)
        let runner = RecordingSecurityRunner()

        let setup = ClaudeDesktopSetup(resolver: resolver, runner: runner)

        do {
            _ = try await setup.authorize()
            XCTFail("Expected setup.authorize to throw resolver error")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, expectedFailure)
            XCTAssertEqual(runner.callCount, 0)
        } catch {
            XCTFail("Expected ReadFailure, got \(error)")
        }
    }

    // Test 6: Runner throws SecurityProcessError / SecurityRunFailure mapped via ClaudeDesktopIPC.
    func testRunnerErrorMapping() async {
        let resolver = FakeHelperResolver()

        // Case A: spawnFailed -> providerSpawnFailed("claude_desktop_helper_spawn_failed")
        let runnerSpawn = RecordingSecurityRunner()
        runnerSpawn.stubbedError = SecurityProcessError.spawnFailed(errno: 1)
        let setupSpawn = ClaudeDesktopSetup(resolver: resolver, runner: runnerSpawn)
        do {
            _ = try await setupSpawn.authorize()
            XCTFail("Expected spawn error")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .unavailable(.providerSpawnFailed("claude_desktop_helper_spawn_failed")))
            let text = CoordinatorStatusItem.claudeDesktopSetupFailureText(failure)
            XCTAssertTrue(text.contains("claude_desktop_helper_spawn_failed"))
        } catch {
            XCTFail("Unexpected error \(error)")
        }

        // Case B: timedOut direct -> transport("claude_desktop_helper_runner_timed_out_clean")
        let runnerTimeout = RecordingSecurityRunner()
        runnerTimeout.stubbedError = SecurityProcessError.timedOut(deadline: 190, cleanup: .clean)
        let setupTimeout = ClaudeDesktopSetup(resolver: resolver, runner: runnerTimeout)
        do {
            _ = try await setupTimeout.authorize()
            XCTFail("Expected timeout error")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .transport("claude_desktop_helper_runner_timed_out_clean"))
            let text = CoordinatorStatusItem.claudeDesktopSetupFailureText(failure)
            XCTAssertTrue(text.contains("claude_desktop_helper_runner_timed_out_clean"))
        } catch {
            XCTFail("Unexpected error \(error)")
        }

        // Case C: SecurityRunFailure with closeFailed -> transport("claude_desktop_helper_runner_timed_out_clean_close_failed")
        let runnerCloseFailed = RecordingSecurityRunner()
        runnerCloseFailed.stubbedError = SecurityRunFailure(
            cause: .timedOut(deadline: 190, cleanup: .clean),
            closeFailure: CloseFailure(stage: "pipe", errno: 9)
        )
        let setupCloseFailed = ClaudeDesktopSetup(resolver: resolver, runner: runnerCloseFailed)
        do {
            _ = try await setupCloseFailed.authorize()
            XCTFail("Expected closeFailed error")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .transport("claude_desktop_helper_runner_timed_out_clean_close_failed"))
            let text = CoordinatorStatusItem.claudeDesktopSetupFailureText(failure)
            XCTAssertTrue(text.contains("claude_desktop_helper_runner_timed_out_clean_close_failed"))
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }
}
