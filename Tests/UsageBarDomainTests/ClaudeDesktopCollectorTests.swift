import Foundation
import XCTest
import UsageBarDomain
import UsageBarProviders
@testable import UsageBarRuntime


private final class FakeHelperResolver: ClaudeDesktopHelperResolving, Sendable {
    let resolvedURL: URL
    let shouldThrow: Error?

    init(resolvedURL: URL = URL(fileURLWithPath: "/Applications/Quota Finch.app/Contents/Helpers/ClaudeDesktopHelper.app/Contents/MacOS/claude-desktop-helper"), shouldThrow: Error? = nil) {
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

final class ClaudeDesktopCollectorTests: XCTestCase {
    func testExactURLArgvTimeoutAndSingleCall() async throws {
        let runner = RecordingSecurityRunner()
        let expectedURL = URL(fileURLWithPath: "/custom/path/Contents/Helpers/ClaudeDesktopHelper.app/Contents/MacOS/claude-desktop-helper")
        let resolver = FakeHelperResolver(resolvedURL: expectedURL)

        let collector = ClaudeDesktopCollector(resolver: resolver, runner: runner)
        let outcome = try await collector.collect()

        XCTAssertEqual(runner.callCount, 1, "Exactly one runner invocation must occur")
        XCTAssertEqual(runner.recordedURL, expectedURL)
        XCTAssertEqual(runner.recordedArgs, ["--collect"])
        XCTAssertEqual(runner.recordedTimeout, 15)

        guard case .success(let windows, _, _, _, _) = outcome else { return XCTFail() }
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows[0].id, "claude.five-hour")
        XCTAssertEqual(windows[0].used, 50.0)
    }

    func testResolverErrorPropagation() async {
        let runner = RecordingSecurityRunner()
        let resolver = FakeHelperResolver(shouldThrow: ReadFailure.unavailable(.providerBinaryMissing))

        let collector = ClaudeDesktopCollector(resolver: resolver, runner: runner)
        do {
            _ = try await collector.collect()
            XCTFail("Must throw resolver error")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .unavailable(.providerBinaryMissing))
            XCTAssertEqual(runner.callCount, 0, "Runner must not be invoked if resolver fails")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRunnerErrorMapping() async {
        let runner = RecordingSecurityRunner()
        runner.stubbedError = SecurityProcessError.timedOut(deadline: 15, cleanup: .clean)
        let resolver = FakeHelperResolver()

        let collector = ClaudeDesktopCollector(resolver: resolver, runner: runner)
        do {
            _ = try await collector.collect()
            XCTFail("Must throw runner error")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .transport("claude_desktop_helper_runner_timed_out_clean"))
            XCTAssertEqual(runner.callCount, 1)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
