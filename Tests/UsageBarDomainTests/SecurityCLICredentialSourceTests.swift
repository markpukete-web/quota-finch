import XCTest
import Foundation
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class SecurityCLICredentialSourceTests: XCTestCase {
    final class MockProcessRunner: SecurityProcessRunning, @unchecked Sendable {
        var results: [Result<SecurityExecutionOutput, Error>] = []
        private(set) var callCount = 0
        private(set) var recordedRequests: [(executableURL: URL, arguments: [String], timeout: TimeInterval)] = []
        private let lock = NSLock()
        var runHandler: ((URL, [String], TimeInterval) throws -> SecurityExecutionOutput)?

        init(results: [Result<SecurityExecutionOutput, Error>] = []) {
            self.results = results
        }

        func run(
            executableURL: URL,
            arguments: [String],
            timeout: TimeInterval
        ) throws -> SecurityExecutionOutput {
            lock.lock()
            defer { lock.unlock() }
            callCount += 1
            recordedRequests.append((executableURL, arguments, timeout))
            if let handler = runHandler {
                return try handler(executableURL, arguments, timeout)
            }
            guard !results.isEmpty else {
                throw SecurityProcessError.spawnFailed(errno: 1)
            }
            let next = results.removeFirst()
            return try next.get()
        }
    }

    final class MutableWallClock: WallClock, @unchecked Sendable {
        var currentTime: Date
        private let lock = NSLock()

        init(currentTime: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
            self.currentTime = currentTime
        }

        var now: Date {
            lock.lock()
            defer { lock.unlock() }
            return currentTime
        }

        func advance(by seconds: TimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            currentTime = currentTime.addingTimeInterval(seconds)
        }
    }

    private let validJSONString = """
    {
      "claudeAiOauth": {
        "accessToken": "sk-ant-test-access-token-12345",
        "refreshToken": "sk-ant-test-refresh-token-67890",
        "expiresAt": 1725555555000
      }
    }
    """

    // MARK: - Happy Path & Hex Decoding

    func testSuccessfulPlainJSONCredentialExtraction() throws {
        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(
                terminationStatus: 0,
                stdoutData: validJSONString.data(using: .utf8)!,
                stderr: ""
            ))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        let cred = try source.currentCredential()

        XCTAssertEqual(cred.accessToken.reveal(), "sk-ant-test-access-token-12345")
        XCTAssertEqual(cred.expiresAt, Date(timeIntervalSince1970: 1725555555))
        XCTAssertEqual(runner.callCount, 1)
        XCTAssertEqual(runner.recordedRequests[0].arguments, ["find-generic-password", "-s", "Claude Code-credentials", "-w"])
    }

    func testSuccessfulHexEncodedCredentialExtraction() throws {
        let rawData = validJSONString.data(using: .utf8)!
        let hexString = rawData.map { String(format: "%02x", $0) }.joined() + "\n"

        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(
                terminationStatus: 0,
                stdoutData: hexString.data(using: .utf8)!,
                stderr: ""
            ))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        let cred = try source.currentCredential()

        XCTAssertEqual(cred.accessToken.reveal(), "sk-ant-test-access-token-12345")
        XCTAssertEqual(cred.expiresAt, Date(timeIntervalSince1970: 1725555555))
    }

    func testSuccessfulHexEncodedWith0xPrefixExtraction() throws {
        let rawData = validJSONString.data(using: .utf8)!
        let hexString = "0x" + rawData.map { String(format: "%02X", $0) }.joined()

        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(
                terminationStatus: 0,
                stdoutData: hexString.data(using: .utf8)!,
                stderr: ""
            ))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        let cred = try source.currentCredential()

        XCTAssertEqual(cred.accessToken.reveal(), "sk-ant-test-access-token-12345")
    }

    func testSuccessfulHexEncodedWithUppercase0XPrefixExtraction() throws {
        let rawData = validJSONString.data(using: .utf8)!
        let hexString = "0X" + rawData.map { String(format: "%02x", $0) }.joined()

        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(
                terminationStatus: 0,
                stdoutData: hexString.data(using: .utf8)!,
                stderr: ""
            ))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        let cred = try source.currentCredential()

        XCTAssertEqual(cred.accessToken.reveal(), "sk-ant-test-access-token-12345")
    }

    // MARK: - Secret Leakage Prevention

    func testSecretNeverLeaksIntoExecutionOutputDiagnostics() {
        let sensitiveToken = "super-secret-oauth-access-token-do-not-leak"
        let sensitiveJSON = """
        {"claudeAiOauth":{"accessToken":"\(sensitiveToken)"}}
        """
        let output = SecurityExecutionOutput(
            terminationStatus: 0,
            stdoutData: sensitiveJSON.data(using: .utf8)!,
            stderr: "no errors"
        )

        let desc = output.description
        let debugDesc = output.debugDescription

        XCTAssertFalse(desc.contains(sensitiveToken), "Description must never leak stdout content")
        XCTAssertFalse(debugDesc.contains(sensitiveToken), "Debug description must never leak stdout content")
        XCTAssertTrue(desc.contains("stdoutBytes: \(sensitiveJSON.utf8.count)"))
    }

    // MARK: - Failure Mappings

    func testBinaryMissingMapsToProviderBinaryMissing() {
        let runner = MockProcessRunner(results: [
            .failure(SecurityProcessError.binaryNotFound(URL(fileURLWithPath: "/usr/bin/security")))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.unavailable(let reason) = error else {
                XCTFail("Expected .unavailable, got \(error)")
                return
            }
            XCTAssertEqual(reason, .providerBinaryMissing)
        }
    }

    func testSpawnFailureMapsToProviderSpawnFailed() {
        let runner = MockProcessRunner(results: [
            .failure(SecurityProcessError.spawnFailed(errno: 13))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.unavailable(let reason) = error else {
                XCTFail("Expected .unavailable, got \(error)")
                return
            }
            guard case .providerSpawnFailed(let detail) = reason else {
                XCTFail("Expected .providerSpawnFailed, got \(reason)")
                return
            }
            XCTAssertTrue(detail.contains("13"))
        }
    }

    func testExit44MapsToCredentialUnreadableNotMissing() {
        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(
                terminationStatus: 44,
                stdoutData: Data(),
                stderr: "security: SecKeychainSearchCopyNext: The specified item could not be found in the keychain.\n"
            ))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.unavailable(let reason) = error else {
                XCTFail("Expected .unavailable, got \(error)")
                return
            }
            XCTAssertEqual(reason, .credentialUnreadable, "Exit 44 is ambiguous — absence and search failure are indistinguishable")
        }
    }

    func testExit45MapsToAuthorizationDeclinedNotNotAsked() {
        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(
                terminationStatus: 45,
                stdoutData: Data(),
                stderr: "security: SecKeychainItemCopyContent: User canceled the operation.\n"
            ))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.unavailable(let reason) = error else {
                XCTFail("Expected .unavailable, got \(error)")
                return
            }
            XCTAssertEqual(reason, .authorizationDeclined, "Exit 45 must map to .authorizationDeclined")
        }
    }

    func testArbitraryNonZeroExitMapsToTransportErrorWithoutLeakingStderr() {
        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(
                terminationStatus: 1,
                stdoutData: Data(),
                stderr: "security: internal sensitive database error\n"
            ))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected .transport, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("exit code 1"))
            XCTAssertFalse(msg.contains("sensitive"), "Stderr must not leak into transport message")
        }
    }

    func testWatchdogTimeoutCleanReapMapsToTransportError() {
        let runner = MockProcessRunner(results: [
            .failure(SecurityProcessError.timedOut(deadline: 3.0, cleanup: .clean))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected .transport, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("timed out after 3.0s and was reaped"))
        }
    }

    func testWatchdogTimeoutUnconfirmedReapMapsToTransportError() {
        let runner = MockProcessRunner(results: [
            .failure(SecurityProcessError.timedOut(deadline: 3.0, cleanup: .unconfirmed(pid: 4242)))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected .transport, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("child unreaped (pid 4242)"))
        }
    }

    func testWatchdogTimeoutDrainTimedOutMapsToTransportError() {
        let runner = MockProcessRunner(results: [
            .failure(SecurityProcessError.timedOut(deadline: 3.0, cleanup: .drainTimedOut))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected .transport, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("output drain timed out"))
        }
    }

    func testUnhandledSignalTerminationMapsToTransportError() {
        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(
                termination: .unhandledSignal(9),
                stdoutData: Data(),
                stderr: ""
            ))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected .transport, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("terminated by signal 9"))
        }
    }

    func testOutputCapExceededMapsToInvalidPayload() {
        let runner = MockProcessRunner(results: [
            .failure(SecurityProcessError.outputCapExceeded(stream: "stdout", bytes: 140_000))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.invalidPayload(let msg) = error else {
                XCTFail("Expected .invalidPayload, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("cap exceeded"))
        }
    }

    func testOutputReadFailedMapsToTransportError() {
        let runner = MockProcessRunner(results: [
            .failure(SecurityProcessError.outputReadFailed(stream: "stdout", errno: 5))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected .transport, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("read failed with errno 5"))
        }
    }

    func testOutputDrainTimedOutMapsToTransportError() {
        let runner = MockProcessRunner(results: [
            .failure(SecurityProcessError.outputDrainTimedOut(childExited: true))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected .transport, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("drain timed out"))
        }
    }

    func testEmptyStdoutMapsToInvalidPayload() {
        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(
                terminationStatus: 0,
                stdoutData: Data(),
                stderr: ""
            ))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected .invalidPayload for empty stdout, got \(error)")
                return
            }
        }
    }

    func testUndecodableNonJSONOutputMapsToUnsupportedPayload() {
        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(
                terminationStatus: 0,
                stdoutData: "not json and not hex!".data(using: .utf8)!,
                stderr: ""
            ))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.unsupportedPayload = error else {
                XCTFail("Expected .unsupportedPayload, got \(error)")
                return
            }
        }
    }

    func testMissingAccessTokenInJSONMapsToInvalidPayload() {
        let badJSON = """
        {"claudeAiOauth": {"expiresAt": 12345}}
        """
        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(
                terminationStatus: 0,
                stdoutData: badJSON.data(using: .utf8)!,
                stderr: ""
            ))
        ])

        let source = SecurityCLICredentialSource(runner: runner)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected .invalidPayload, got \(error)")
                return
            }
        }
    }

    // MARK: - Negative Cache

    func testNegativeCacheThrottlesRepeatedExit45ScheduledReads() throws {
        let clock = MutableWallClock()
        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(terminationStatus: 45, stdoutData: Data(), stderr: "denied"))
        ])

        let source = SecurityCLICredentialSource(clock: clock, runner: runner)

        // Read 1: live shellout -> exit 45 -> .authorizationDeclined (cached)
        XCTAssertThrowsError(try source.currentCredential(intent: .scheduled)) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail() }
            XCTAssertEqual(reason, .authorizationDeclined)
        }
        XCTAssertEqual(runner.callCount, 1)

        // Read 2: 5 minutes later, scheduled read -> returned from negative cache without calling runner!
        clock.advance(by: 300)
        XCTAssertThrowsError(try source.currentCredential(intent: .scheduled)) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail() }
            XCTAssertEqual(reason, .authorizationDeclined)
        }
        XCTAssertEqual(runner.callCount, 1, "Runner must NOT be invoked when negative cache is active")

        // Read 3: 11 minutes after initial failure -> negative cache expired -> runner invoked!
        clock.advance(by: 360) // total 660s > 600s
        runner.results.append(.success(SecurityExecutionOutput(
            terminationStatus: 0,
            stdoutData: validJSONString.data(using: .utf8)!,
            stderr: ""
        )))
        let cred = try source.currentCredential(intent: .scheduled)
        XCTAssertEqual(cred.accessToken.reveal(), "sk-ant-test-access-token-12345")
        XCTAssertEqual(runner.callCount, 2, "Runner must be invoked after negative cache expiry")
    }

    func testNegativeCacheDurationIsTenMinutes() {
        XCTAssertEqual(SecurityCLICredentialSource.defaultNegativeCacheDuration, 600)
    }

    func testNegativeCacheExpiresExactlyAtTheConfiguredDeadline() throws {
        let clock = MutableWallClock()
        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(terminationStatus: 45, stdoutData: Data(), stderr: "denied"))
        ])
        let source = SecurityCLICredentialSource(clock: clock, runner: runner)

        XCTAssertThrowsError(try source.currentCredential(intent: .scheduled))
        XCTAssertEqual(runner.callCount, 1)

        // One second inside the deadline: still served from the cache.
        clock.advance(by: SecurityCLICredentialSource.defaultNegativeCacheDuration - 1)
        XCTAssertThrowsError(try source.currentCredential(intent: .scheduled))
        XCTAssertEqual(runner.callCount, 1, "Still inside the deadline, the runner must not be invoked")

        // Exactly at expiry: cached refusal must no longer block recovery.
        clock.advance(by: 1)
        runner.results.append(.success(SecurityExecutionOutput(
            terminationStatus: 45, stdoutData: Data(), stderr: "denied")))
        XCTAssertThrowsError(try source.currentCredential(intent: .scheduled))
        XCTAssertEqual(runner.callCount, 2, "At the deadline, the runner must be invoked")
    }

    func testItemNotFoundExit44IsNotNegativelyCached() throws {
        let clock = MutableWallClock()
        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(terminationStatus: 44, stdoutData: Data(), stderr: "not found")),
            .success(SecurityExecutionOutput(terminationStatus: 44, stdoutData: Data(), stderr: "not found"))
        ])
        let source = SecurityCLICredentialSource(clock: clock, runner: runner)

        XCTAssertThrowsError(try source.currentCredential(intent: .scheduled)) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail() }
            XCTAssertEqual(reason, .credentialUnreadable)
        }
        XCTAssertEqual(runner.callCount, 1)

        // The very next scheduled tick must try again rather than serve a cached miss.
        clock.advance(by: 60)
        XCTAssertThrowsError(try source.currentCredential(intent: .scheduled)) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail() }
            XCTAssertEqual(reason, .credentialUnreadable)
        }
        XCTAssertEqual(runner.callCount, 2, "Exit 44 must be retried at ordinary cadence, never cached")
    }

    func testWatchdogTimeoutIsNegativelyCached() throws {
        let runner = MockProcessRunner(results: [
            .failure(SecurityProcessError.timedOut(deadline: 3.0, cleanup: .clean)),
            .failure(SecurityProcessError.timedOut(deadline: 3.0, cleanup: .clean))
        ])

        let source = SecurityCLICredentialSource(runner: runner)

        // Read 1: Timeout -> cached
        XCTAssertThrowsError(try source.currentCredential(intent: .scheduled)) { error in
            guard case ReadFailure.transport = error else { return XCTFail() }
        }
        XCTAssertEqual(runner.callCount, 1)

        // Read 2: Scheduled read returns cached failure without calling runner again
        XCTAssertThrowsError(try source.currentCredential(intent: .scheduled)) { error in
            guard case ReadFailure.transport = error else { return XCTFail() }
        }
        XCTAssertEqual(runner.callCount, 1, "Runner must NOT be invoked when watchdog timeout is negatively cached")
    }

    func testUserInitiatedReadBypassesNegativeCacheAndClearsItOnSuccess() throws {
        let clock = MutableWallClock()
        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(terminationStatus: 45, stdoutData: Data(), stderr: "denied")),
            .success(SecurityExecutionOutput(terminationStatus: 0, stdoutData: validJSONString.data(using: .utf8)!, stderr: ""))
        ])

        let source = SecurityCLICredentialSource(clock: clock, runner: runner)

        // Read 1: Scheduled read fails and enters negative cache
        XCTAssertThrowsError(try source.currentCredential(intent: .scheduled))
        XCTAssertEqual(runner.callCount, 1)

        // Read 2: User clicks Refresh -> userInitiated bypasses negative cache!
        let cred = try source.currentCredential(intent: .userInitiated)
        XCTAssertEqual(cred.accessToken.reveal(), "sk-ant-test-access-token-12345")
        XCTAssertEqual(runner.callCount, 2, "User initiated read must bypass negative cache")

        // Read 3: Subsequent scheduled read succeeds without runner error because cache was cleared
        runner.results.append(.success(SecurityExecutionOutput(
            terminationStatus: 0,
            stdoutData: validJSONString.data(using: .utf8)!,
            stderr: ""
        )))
        let cred3 = try source.currentCredential(intent: .scheduled)
        XCTAssertEqual(cred3.accessToken.reveal(), "sk-ant-test-access-token-12345")
        XCTAssertEqual(runner.callCount, 3)
    }

    // MARK: - In-Progress Concurrency Gate & Generation Check

    func testConcurrentLookupRejectsSecondCallerWithoutExtraSpawn() throws {
        let runner = MockProcessRunner()
        let barrier = DispatchSemaphore(value: 0)
        let unblock = DispatchSemaphore(value: 0)

        runner.runHandler = { _, _, _ in
            barrier.signal()
            _ = unblock.wait(timeout: .now() + 2.0)
            return SecurityExecutionOutput(terminationStatus: 0, stdoutData: self.validJSONString.data(using: .utf8)!, stderr: "")
        }

        let source = SecurityCLICredentialSource(runner: runner)
        let queue = DispatchQueue(label: "test.concurrent.lookup", attributes: .concurrent)

        let done1 = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var cred1: ObservedAccessCredential?
        var error2: Error?

        queue.async {
            let res = try? source.currentCredential(intent: .scheduled)
            lock.lock()
            cred1 = res
            lock.unlock()
            done1.signal()
        }

        // Wait until first query has entered the runner
        XCTAssertEqual(barrier.wait(timeout: .now() + 2.0), .success)

        // Second call must be rejected immediately by the in-progress gate
        XCTAssertThrowsError(try source.currentCredential(intent: .userInitiated)) { err in
            error2 = err
        }
        guard case ReadFailure.transport(let msg)? = error2 as? ReadFailure else {
            XCTFail("Expected transport error for concurrent lookup, got \(String(describing: error2))")
            return
        }
        XCTAssertTrue(msg.contains("already in progress"))
        XCTAssertEqual(runner.callCount, 1, "Second caller must not invoke runner")

        // Unblock first caller
        unblock.signal()
        XCTAssertEqual(done1.wait(timeout: .now() + 2.0), .success)
        lock.lock()
        let resultCred = cred1
        lock.unlock()
        XCTAssertNotNil(resultCred)
    }

    // MARK: - Status Item Wording Guard

    @MainActor
    func testUnreadableCredentialIsNotRenderedAsDefinitivelyMissing() {
        let unreadableHint = CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .credentialUnreadable)
        let missingHint = CoordinatorStatusItem.unavailabilityHint(provider: .claude, reason: .credentialMissing)
        XCTAssertNotEqual(unreadableHint, missingHint, "An ambiguous read must not reuse the definitive missing-credential wording in hint")
        XCTAssertFalse(unreadableHint.lowercased().contains("missing"), "Ambiguity must not be reported as absence in hint")

        let unreadableDetail = CoordinatorStatusItem.unavailabilityDetail(.credentialUnreadable)
        let missingDetail = CoordinatorStatusItem.unavailabilityDetail(.credentialMissing)
        XCTAssertNotEqual(unreadableDetail, missingDetail, "An ambiguous read must not reuse the definitive missing-credential wording in detail")
        XCTAssertFalse(unreadableDetail.lowercased().contains("missing"), "Ambiguity must not be reported as absence in detail")
    }

    // MARK: - Intent Deadlines (B5)

    func testAllIntentsUseConfiguredExecutionTimeout() throws {
        let runner = MockProcessRunner(results: [
            .success(SecurityExecutionOutput(terminationStatus: 0, stdoutData: validJSONString.data(using: .utf8)!, stderr: "")),
            .success(SecurityExecutionOutput(terminationStatus: 0, stdoutData: validJSONString.data(using: .utf8)!, stderr: "")),
            .success(SecurityExecutionOutput(terminationStatus: 0, stdoutData: validJSONString.data(using: .utf8)!, stderr: ""))
        ])

        let source = SecurityCLICredentialSource(
            timeout: 3.0,
            runner: runner
        )

        _ = try source.currentCredential(intent: .scheduled)
        XCTAssertEqual(runner.recordedRequests[0].timeout, 3.0, "Scheduled read must use configured timeout")

        _ = try source.currentCredential(intent: .wake)
        XCTAssertEqual(runner.recordedRequests[1].timeout, 3.0, "Wake read must use configured timeout")

        _ = try source.currentCredential(intent: .userInitiated)
        XCTAssertEqual(runner.recordedRequests[2].timeout, 3.0, "User-initiated read must use configured timeout")
    }

    // MARK: - DefaultSecurityProcessRunner Hermetic Tests (Mock Syscalls)

    final class MockSecuritySyscalls: SecuritySyscalls, @unchecked Sendable {
        var sigactionHandler: ((Int32, UnsafePointer<sigaction>?, UnsafeMutablePointer<sigaction>?) -> Int32)?
        var pipeHandler: ((UnsafeMutablePointer<Int32>) -> Int32)?
        var fcntlHandler: ((Int32, Int32, Int32) -> Int32)?
        var closeHandler: ((Int32) -> Int32)?
        var spawnHandler: ((UnsafeMutablePointer<pid_t>, String, UnsafePointer<posix_spawn_file_actions_t?>?, UnsafePointer<posix_spawnattr_t?>?, [UnsafeMutablePointer<CChar>?], [UnsafeMutablePointer<CChar>?]) -> Int32)?
        var waitpidHandler: ((pid_t, UnsafeMutablePointer<Int32>?, Int32) -> pid_t)?
        var killHandler: ((pid_t, Int32) -> Int32)?
        var readHandler: ((Int32, UnsafeMutableRawPointer, Int) -> Int)?
        var pollHandler: ((UnsafeMutablePointer<pollfd>?, nfds_t, Int32) -> Int32)?

        var closedFds: [Int32] = []
        var killedSignals: [(pid: pid_t, sig: Int32)] = []
        private let lock = NSLock()

        func sigaction(_ sig: Int32, _ act: UnsafePointer<sigaction>?, _ oact: UnsafeMutablePointer<sigaction>?) -> Int32 {
            if let handler = sigactionHandler {
                return handler(sig, act, oact)
            }
            if let oact = oact {
                oact.pointee = Darwin.sigaction()
                oact.pointee.__sigaction_u.__sa_handler = SIG_DFL
                oact.pointee.sa_flags = 0
            }
            return 0
        }

        private var nextPipeFd: Int32 = 10
        func pipe(_ fds: UnsafeMutablePointer<Int32>) -> Int32 {
            if let handler = pipeHandler {
                return handler(fds)
            }
            lock.lock()
            defer { lock.unlock() }
            fds[0] = nextPipeFd
            fds[1] = nextPipeFd + 1
            nextPipeFd += 2
            return 0
        }

        func fcntl(_ fd: Int32, _ cmd: Int32, _ arg: Int32) -> Int32 {
            if let handler = fcntlHandler {
                return handler(fd, cmd, arg)
            }
            if cmd == F_GETFL { return 0 }
            if cmd == F_SETFL { return 0 }
            if cmd == F_SETFD { return 0 }
            if cmd == F_DUPFD_CLOEXEC { return fd + 20 }
            return 0
        }

        func close(_ fd: Int32) -> Int32 {
            lock.lock()
            closedFds.append(fd)
            lock.unlock()
            if let handler = closeHandler {
                return handler(fd)
            }
            return 0
        }

        func spawn(
            _ pid: UnsafeMutablePointer<pid_t>,
            _ path: String,
            _ file_actions: UnsafePointer<posix_spawn_file_actions_t?>?,
            _ attrp: UnsafePointer<posix_spawnattr_t?>?,
            _ argv: [UnsafeMutablePointer<CChar>?],
            _ envp: [UnsafeMutablePointer<CChar>?]
        ) -> Int32 {
            if let handler = spawnHandler {
                return handler(pid, path, file_actions, attrp, argv, envp)
            }
            pid.pointee = 9999
            return 0
        }

        func waitpid(_ pid: pid_t, _ stat_loc: UnsafeMutablePointer<Int32>?, _ options: Int32) -> pid_t {
            if let handler = waitpidHandler {
                return handler(pid, stat_loc, options)
            }
            stat_loc?.pointee = 0
            return pid
        }

        func kill(_ pid: pid_t, _ sig: Int32) -> Int32 {
            lock.lock()
            killedSignals.append((pid: pid, sig: sig))
            lock.unlock()
            if let handler = killHandler {
                return handler(pid, sig)
            }
            return 0
        }

        func read(_ fd: Int32, _ buf: UnsafeMutableRawPointer, _ nbyte: Int) -> Int {
            if let handler = readHandler {
                return handler(fd, buf, nbyte)
            }
            return 0 // EOF
        }

        func poll(_ fds: UnsafeMutablePointer<pollfd>?, _ nfds: nfds_t, _ timeout: Int32) -> Int32 {
            if let handler = pollHandler {
                return handler(fds, nfds, timeout)
            }
            return 0
        }
    }

    func testDefaultSecurityProcessRunnerCleanExit0() throws {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls)

        var readCall = 0
        syscalls.readHandler = { fd, buf, nbyte in
            readCall += 1
            if readCall == 1 {
                let data = self.validJSONString.data(using: .utf8)!
                data.copyBytes(to: buf.assumingMemoryBound(to: UInt8.self), count: data.count)
                return data.count
            }
            return 0 // EOF
        }

        let output = try runner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/security"),
            arguments: ["find-generic-password", "-s", "Claude Code-credentials", "-w"],
            timeout: 3.0
        )

        XCTAssertEqual(output.termination, .exit(0))
        XCTAssertEqual(output.terminationStatus, 0)
        XCTAssertEqual(output.stdoutData, validJSONString.data(using: .utf8)!)

        // Verify every descriptor closed was closed at most once (R4)
        let closed = syscalls.closedFds
        let duplicates = closed.filter { fd in closed.filter { $0 == fd }.count > 1 }
        XCTAssertTrue(duplicates.isEmpty, "No descriptor must be double-closed: \(duplicates)")
    }

    func testDefaultSecurityProcessRunnerPreservesSignalTermination() throws {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls)

        syscalls.waitpidHandler = { pid, stat_loc, options in
            stat_loc?.pointee = 9 // Lower 7 bits = 9 (SIGKILL)
            return pid
        }

        let output = try runner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/security"),
            arguments: ["find-generic-password"],
            timeout: 3.0
        )

        XCTAssertEqual(output.termination, .unhandledSignal(9))
        XCTAssertEqual(output.terminationStatus, 137) // 128 + 9
    }

    func testDefaultSecurityProcessRunnerECHILDThrowsWaitFailedWithoutSynthesizingExit0() {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls)

        syscalls.waitpidHandler = { pid, stat_loc, options in
            errno = ECHILD
            return -1
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 3.0
            )
        ) { error in
            guard case SecurityProcessError.waitFailed(let err, _) = error else {
                XCTFail("Expected waitFailed(errno: ECHILD), got \(error)")
                return
            }
            XCTAssertEqual(err, ECHILD, "ECHILD must never be synthesized as exit zero")
        }
    }

    func testDefaultSecurityProcessRunnerOutputCapExceededEntersBoundedTeardown() {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls, stdoutCap: 100)

        var reads = 0
        syscalls.readHandler = { fd, buf, nbyte in
            reads += 1
            if reads > 2 { return 0 } // cap-removal mutants must still terminate
            let toWrite = min(200, nbyte)
            buf.initializeMemory(as: UInt8.self, repeating: 0x41, count: toWrite)
            return toWrite
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 3.0
            )
        ) { error in
            guard case SecurityProcessError.outputCapExceeded(let stream, let bytes, _) = error else {
                XCTFail("Expected outputCapExceeded, got \(error)")
                return
            }
            XCTAssertEqual(stream, "stdout")
            XCTAssertEqual(bytes, 200)
        }

        // Verify every descriptor closed was closed at most once (R4)
        let closed = syscalls.closedFds
        let duplicates = closed.filter { fd in closed.filter { $0 == fd }.count > 1 }
        XCTAssertTrue(duplicates.isEmpty, "No descriptor must be double-closed: \(duplicates)")
    }

    func testDefaultSecurityProcessRunnerReadErrorThrowsOutputReadFailed() {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls)

        syscalls.readHandler = { fd, buf, nbyte in
            errno = EIO
            return -1
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 3.0
            )
        ) { error in
            guard case SecurityProcessError.outputReadFailed(let stream, let err, _) = error else {
                XCTFail("Expected outputReadFailed, got \(error)")
                return
            }
            XCTAssertEqual(stream, "stdout")
            XCTAssertEqual(err, EIO)
        }
    }

    func testDefaultSecurityProcessRunnerIncompatibleSIGCHLDThrows() {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls)

        syscalls.sigactionHandler = { sig, act, oact in
            if let oact = oact {
                oact.pointee = Darwin.sigaction()
                // Return a non-SIG_DFL, non-SIG_IGN custom handler
                oact.pointee.__sigaction_u.__sa_handler = { _ in }
                oact.pointee.sa_flags = 0
            }
            return 0
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 3.0
            )
        ) { error in
            guard case SecurityProcessError.incompatibleSignalDisposition(let msg) = error else {
                XCTFail("Expected incompatibleSignalDisposition, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("SIGCHLD handler is custom"))
        }
    }

    func testDefaultSecurityProcessRunnerDoubleClosePreventionOnNormalizationFailure() {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls)

        // Force pipe to return fds <= STDERR_FILENO (0, 1, 2) to test normalization failure with distinct fds
        var pipeCall = 0
        syscalls.pipeHandler = { fds in
            pipeCall += 1
            if pipeCall == 1 {
                fds[0] = 0
                fds[1] = 1
            } else {
                fds[0] = 2
                fds[1] = 3
            }
            return 0
        }
        syscalls.fcntlHandler = { fd, cmd, arg in
            if cmd == F_DUPFD_CLOEXEC {
                errno = EMFILE
                return -1
            }
            return 0
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 3.0
            )
        ) { error in
            guard case SecurityProcessError.spawnFailed(let err) = error else {
                XCTFail("Expected spawnFailed(errno: EMFILE), got \(error)")
                return
            }
            XCTAssertEqual(err, EMFILE)
        }

        let closed = syscalls.closedFds
        let duplicates = closed.filter { fd in closed.filter { $0 == fd }.count > 1 }
        XCTAssertTrue(duplicates.isEmpty, "No descriptor must be double-closed on normalization failure: \(duplicates)")
    }

    func testDefaultSecurityProcessRunnerDoubleClosePreventionOnSpawnFailure() {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls)

        syscalls.spawnHandler = { pid, path, actions, attr, argv, envp in
            return 13 // EACCES
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 3.0
            )
        ) { error in
            guard case SecurityProcessError.spawnFailed(let err) = error else {
                XCTFail("Expected spawnFailed(errno: 13), got \(error)")
                return
            }
            XCTAssertEqual(err, 13)
        }

        let closed = syscalls.closedFds
        let duplicates = closed.filter { fd in closed.filter { $0 == fd }.count > 1 }
        XCTAssertTrue(duplicates.isEmpty, "No descriptor must be double-closed on spawn failure: \(duplicates)")
    }

    // MARK: - Q1, Q2, Q3, Q4 Syscall & Mapping Unit Tests

    func testDefaultSecurityProcessRunnerFreshWaitPrecedesSignalAndReapNeverSignals() throws {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls)

        // Induce setup delay so execution deadline is already exceeded before loop entry and waitpid check,
        // proving that fresh wait reaps the child and skips signals even when deadline is overdue (Q1, T3).
        syscalls.fcntlHandler = { fd, cmd, arg in
            usleep(3000) // 3ms delay ensures clock.now >= execDeadline before loop entry
            return 0
        }
        syscalls.waitpidHandler = { pid, stat_loc, options in
            stat_loc?.pointee = 0
            return pid
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 0.001
            )
        ) { error in
            guard case SecurityProcessError.timedOut(let deadline, let cleanup) = error else {
                XCTFail("Expected timedOut on overdue boundary, got \(error)")
                return
            }
            XCTAssertEqual(cleanup, .clean, "Reaped child must report clean cleanup (Q1, T3)")
            XCTAssertTrue(syscalls.killedSignals.isEmpty, "Reaped child must NEVER receive SIGTERM or SIGKILL even when deadline is overdue (Q1, T3)")
        }
    }

    func testDefaultSecurityProcessRunnerOverdueBoundaryWithEINTRNeverSignals() throws {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls)

        // Induce setup delay so execution deadline is already exceeded before loop entry and waitpid check (Q1, T3).
        syscalls.fcntlHandler = { fd, cmd, arg in
            usleep(3000) // 3ms delay ensures clock.now >= execDeadline before loop entry
            return 0
        }

        var waitCount = 0
        syscalls.waitpidHandler = { pid, stat_loc, options in
            waitCount += 1
            if waitCount == 1 {
                errno = EINTR
                return -1
            }
            stat_loc?.pointee = 0
            return pid
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 0.001
            )
        ) { error in
            guard case SecurityProcessError.timedOut(let deadline, let cleanup) = error else {
                XCTFail("Expected timedOut, got \(error)")
                return
            }
            XCTAssertEqual(cleanup, .clean)
            XCTAssertTrue(syscalls.killedSignals.isEmpty, "EINTR on overdue waitpid must NEVER send signals (Q1, T3)")
        }
    }

    func testDefaultSecurityProcessRunnerOverdueBoundaryWithECHILDNeverSignals() {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls)

        // Induce setup delay so execution deadline is already exceeded before loop entry and waitpid check (Q1, T3).
        syscalls.fcntlHandler = { fd, cmd, arg in
            usleep(3000) // 3ms delay ensures clock.now >= execDeadline before loop entry
            return 0
        }

        syscalls.waitpidHandler = { pid, stat_loc, options in
            errno = ECHILD
            return -1
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 0.001
            )
        ) { error in
            guard case SecurityProcessError.timedOut(let deadline, let cleanup) = error else {
                XCTFail("Expected timedOut, got \(error)")
                return
            }
            XCTAssertEqual(cleanup, .statusLostECHILD)
            XCTAssertTrue(syscalls.killedSignals.isEmpty, "ECHILD on overdue waitpid must NEVER send signals (Q1, T3)")
        }
    }

    func testOverdueKillBoundaryRequiresFreshWaitForReapECHILDAndEINTR() {
        for result in ["reap", "ECHILD", "EINTR"] {
            let calls = MockSecuritySyscalls()
            let runner = DefaultSecurityProcessRunner(syscalls: calls, termGrace: 0.001, reapGrace: 0.5)
            calls.fcntlHandler = { _, _, _ in usleep(3000); return 0 }
            var count = 0
            calls.waitpidHandler = { pid, status, _ in
                count += 1
                if result == "ECHILD" { errno = ECHILD; return -1 }
                if result == "EINTR" && count == 1 { errno = EINTR; return -1 }
                status?.pointee = 0
                return pid
            }
            XCTAssertThrowsError(try runner.run(executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                                               arguments: [], timeout: 0.001)) { error in
                guard case SecurityProcessError.timedOut(_, let cleanup) = error else { return XCTFail("\(result): \(error)") }
                XCTAssertEqual(cleanup, result == "ECHILD" ? .statusLostECHILD : .clean)
            }
            XCTAssertTrue(calls.killedSignals.isEmpty, "\(result): overdue KILL requires fresh running result")
        }
    }

    func testDefaultSecurityProcessRunnerTimeoutWithECHILDReportsStatusLostNotClean() {
        let syscalls = MockSecuritySyscalls()
        // Very short timeout to trigger timeout immediately
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls, termGrace: 0.05, reapGrace: 0.05)

        var callCount = 0
        syscalls.waitpidHandler = { pid, stat_loc, options in
            callCount += 1
            if callCount == 1 {
                // Advance clock past the 1ms execution deadline
                usleep(2000)
                // Confirmed running so SIGTERM can be sent
                return 0
            } else {
                // Subsequent wait encounters ECHILD (ownership/status lost)
                errno = ECHILD
                return -1
            }
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 0.001
            )
        ) { error in
            guard case SecurityProcessError.timedOut(let deadline, let cleanup) = error else {
                XCTFail("Expected timedOut, got \(error)")
                return
            }
            XCTAssertEqual(cleanup, .statusLostECHILD, "Timeout followed by ECHILD must report .statusLostECHILD, never .clean (Q2)")
        }
    }

    func testDefaultSecurityProcessRunnerOutputCapExceededWithUnconfirmedReapDeadlineCarriesBoth() {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls, stdoutCap: 100, termGrace: 0.02, reapGrace: 0.02)

        syscalls.readHandler = { fd, buf, nbyte in
            let toWrite = min(200, nbyte)
            buf.initializeMemory(as: UInt8.self, repeating: 0x41, count: toWrite)
            return toWrite
        }

        let passiveReapDone = DispatchSemaphore(value: 0)
        var waitpidCalls = 0
        syscalls.waitpidHandler = { pid, stat_loc, options in
            if options == 0 {
                // Passive background reaper (blocking wait) establishing realistic passive completion (T2)
                stat_loc?.pointee = 0
                passiveReapDone.signal()
                return pid
            }
            // Foreground non-blocking wait (WNOHANG)
            waitpidCalls += 1
            if waitpidCalls > 250 {
                // Finite scripted fixture escape so deadline mutations fail cleanly rather than spinning forever (T1)
                stat_loc?.pointee = 0
                return pid
            }
            usleep(1000) // Sleep 1ms per call so 40ms reap deadline naturally expires
            return 0
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 3.0
            )
        ) { error in
            guard case SecurityProcessError.outputCapExceeded(let stream, let bytes, let cleanup) = error else {
                XCTFail("Expected outputCapExceeded, got \(error)")
                return
            }
            XCTAssertEqual(stream, "stdout")
            XCTAssertEqual(bytes, 200)
            XCTAssertEqual(cleanup, .unconfirmed(pid: 9999), "Output cap failure must carry unconfirmed cleanup when reap deadline expires (Q2)")
        }

        // T2: Verify passive reaper completes and runner state clears to idle
        let waitResult = passiveReapDone.wait(timeout: .now() + 1.0)
        XCTAssertEqual(waitResult, .success, "Passive reaper must be invoked and complete (T2)")
        for _ in 0..<50 {
            if runner.state == .idle { break }
            usleep(10000)
        }
        XCTAssertEqual(runner.state, .idle, "Passive reaper completion must reset state to idle (T2)")
    }

    func testDefaultSecurityProcessRunnerOutputCapExceededWithDrainTimeoutCarriesBothNotExecutionTimeout() {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls, stdoutCap: 100, drainBudget: 0.02)

        var readCount = 0
        syscalls.readHandler = { fd, buf, nbyte in
            readCount += 1
            if readCount == 1 {
                let toWrite = min(200, nbyte)
                buf.initializeMemory(as: UInt8.self, repeating: 0x41, count: toWrite)
                return toWrite
            }
            if readCount > 250 {
                // Finite scripted fixture escape so drain deadline mutations fail cleanly rather than spinning forever (T1)
                return 0 // EOF
            }
            // Keep returning EAGAIN so EOF is never reached during normal drain budget
            usleep(1000) // Sleep 1ms so 20ms drain budget naturally elapses
            errno = EAGAIN
            return -1
        }

        // Child reaps immediately upon wait
        syscalls.waitpidHandler = { pid, stat_loc, options in
            stat_loc?.pointee = 0
            return pid
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 3.0
            )
        ) { error in
            guard case SecurityProcessError.outputCapExceeded(let stream, let bytes, let cleanup) = error else {
                XCTFail("Expected outputCapExceeded, got \(error)")
                return
            }
            XCTAssertEqual(stream, "stdout")
            XCTAssertEqual(bytes, 200)
            XCTAssertEqual(cleanup, .drainTimedOut, "Output cap with drain timeout must report .drainTimedOut, not execution timeout (Q2)")
        }
    }

    func testDefaultSecurityProcessRunnerCloseFailureReportedAsError() {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls)

        syscalls.closeHandler = { fd in
            errno = EIO
            return -1
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 3.0
            )
        ) { error in
            guard case SecurityProcessError.closeFailed(let stage, let err) = error else {
                XCTFail("Expected closeFailed, got \(error)")
                return
            }
            XCTAssertEqual(stage, "parentWriter")
            XCTAssertEqual(err, EIO, "Close failure must be reported with errno and stage (Q3)")
        }
    }

    // MARK: - Q2a Specific Tests

    func testDefaultSecurityProcessRunnerDirectFinalReapExpirySetsTimeoutOrigin() {
        let syscalls = MockSecuritySyscalls()
        // Extremely short timeouts so that final reap deadline is reached at loop entry
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls, termGrace: 0.001, reapGrace: 0.001)

        // Setup delay so final reap deadline has already expired before loop evaluates waitpid
        syscalls.fcntlHandler = { fd, cmd, arg in
            usleep(3000)
            return 0
        }

        var foregroundWaits = 0
        syscalls.waitpidHandler = { pid, stat_loc, options in
            if options == 0 { stat_loc?.pointee = 0; return pid }
            foregroundWaits += 1
            if foregroundWaits > 250 { stat_loc?.pointee = 0; return pid }
            usleep(1000)
            return 0 // finite fallback if a deadline guard is mutated
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 0.001
            )
        ) { error in
            guard case SecurityProcessError.timedOut(_, let cleanup) = error else {
                XCTFail("Expected timedOut on direct final reap expiry, got \(error) (Q2a)")
                return
            }
            XCTAssertEqual(cleanup, .unconfirmed(pid: 9999), "Direct final reap expiry must report .timedOut with .unconfirmed cleanup, not bare retained child (Q2a)")
        }
    }

    func testDefaultSecurityProcessRunnerTimelyExitWithDrainCrossingExecutionDeadlineDoesNotReportExecutionTimeout() throws {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls, drainBudget: 0.25)

        var readCall = 0
        syscalls.readHandler = { fd, buf, nbyte in
            readCall += 1
            if readCall == 1 {
                // Child reaped within execution budget, but buffered read takes time that crosses execDeadline
                usleep(75000)
                let payload = "{\"access_token\":\"secret-token-123\"}\n"
                let count = min(payload.utf8.count, nbyte)
                let bytes = Array(payload.utf8)[0..<count]
                bytes.withUnsafeBytes { raw in
                    buf.copyMemory(from: raw.baseAddress!, byteCount: count)
                }
                return count
            }
            return 0 // EOF
        }

        syscalls.waitpidHandler = { pid, stat_loc, options in
            // Child was reaped immediately at t < timeout
            stat_loc?.pointee = 0
            return pid
        }

        let output = try runner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/security"),
            arguments: ["find-generic-password"],
            timeout: 0.05 // enough setup margin; first read deliberately crosses this deadline
        )

        XCTAssertEqual(output.terminationStatus, 0)
        let stdoutStr = String(data: output.stdoutData, encoding: .utf8)
        XCTAssertTrue(stdoutStr?.contains("secret-token-123") == true, "Timely child exit must not be converted to timeout just because drain crossed execution deadline (Q2a)")
    }

    // MARK: - Q3a Specific Tests

    func testDefaultSecurityProcessRunnerSetupFailureWithCloseFailureCarriesBothInSecurityRunFailure() {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls)

        var pipeCallCount = 0
        syscalls.pipeHandler = { fds in
            pipeCallCount += 1
            if pipeCallCount == 1 {
                fds[0] = 10
                fds[1] = 11
                return 0 // first pipe succeeds
            }
            errno = ENFILE // second pipe fails
            return -1
        }

        syscalls.closeHandler = { fd in
            errno = EIO // closing first pipe fails
            return -1
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 3.0
            )
        ) { error in
            guard let runFailure = error as? SecurityRunFailure else {
                XCTFail("Expected SecurityRunFailure, got \(error) (Q3a)")
                return
            }
            XCTAssertEqual(runFailure.cause, .spawnFailed(errno: ENFILE))
            XCTAssertEqual(runFailure.closeFailure, CloseFailure(stage: "pipeSetup", errno: EIO))
        }
    }

    func testDefaultSecurityProcessRunnerOutputCapExceededWithCloseFailureCarriesBothInSecurityRunFailure() {
        let syscalls = MockSecuritySyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: syscalls, stdoutCap: 100)

        syscalls.readHandler = { fd, buf, nbyte in
            let toWrite = min(200, nbyte)
            buf.initializeMemory(as: UInt8.self, repeating: 0x41, count: toWrite)
            return toWrite
        }

        syscalls.waitpidHandler = { pid, stat_loc, options in
            stat_loc?.pointee = 0
            return pid
        }

        syscalls.closeHandler = { fd in
            errno = EIO
            return -1
        }

        XCTAssertThrowsError(
            try runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password"],
                timeout: 3.0
            )
        ) { error in
            guard let runFailure = error as? SecurityRunFailure else {
                XCTFail("Expected SecurityRunFailure, got \(error) (Q3a)")
                return
            }
            XCTAssertEqual(runFailure.cause, .outputCapExceeded(stream: "stdout", bytes: 200, cleanup: .clean))
            XCTAssertEqual(runFailure.closeFailure, CloseFailure(stage: "parentWriter", errno: EIO))
        }
    }

    func testSecurityCLICredentialSourceFormatsSecurityRunFailureDetail() {
        final class RunFailureMockRunner: SecurityProcessRunning {
            func run(executableURL: URL, arguments: [String], timeout: TimeInterval) throws -> SecurityExecutionOutput {
                throw SecurityRunFailure(
                    cause: .spawnFailed(errno: 13),
                    closeFailure: CloseFailure(stage: "pipeSetup", errno: 5)
                )
            }
        }

        let source = SecurityCLICredentialSource(
            runner: RunFailureMockRunner()
        )

        XCTAssertThrowsError(try source.currentCredential(intent: .userInitiated)) { error in
            guard case ReadFailure.unavailable(.providerSpawnFailed(let detail)) = error else {
                XCTFail("Expected providerSpawnFailed, got \(error)")
                return
            }
            XCTAssertTrue(detail.contains("spawn failed with errno 13"), "Detail should contain primary cause: \(detail)")
            XCTAssertTrue(detail.contains("close failed at pipeSetup with errno 5"), "Detail should contain close failure: \(detail)")
        }
    }

    func testSecurityCLICredentialSourceNegativelyCachesTimeoutEvenWithCloseFailure() {
        let runner = MockProcessRunner(results: [
            .failure(SecurityRunFailure(
                cause: .timedOut(deadline: 3.0, cleanup: .clean),
                closeFailure: CloseFailure(stage: "parentWriter", errno: 5)
            ))
        ])

        let clock = MutableWallClock()
        let source = SecurityCLICredentialSource(
            clock: clock,
            runner: runner
        )

        // First scheduled read fails with timeout + close failure and enters negative cache
        XCTAssertThrowsError(try source.currentCredential(intent: .scheduled)) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected transport error, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("close failed at parentWriter with errno 5"))
        }
        XCTAssertEqual(runner.callCount, 1)

        // Second scheduled read at t + 10s should be throttled by negative cache (no runner invocation)
        clock.advance(by: 10)
        XCTAssertThrowsError(try source.currentCredential(intent: .scheduled)) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected cached transport error, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("close failed at parentWriter with errno 5"))
        }
        XCTAssertEqual(runner.callCount, 1, "Runner must NOT be invoked when negative cache is active for timeout with close failure")
    }
}
