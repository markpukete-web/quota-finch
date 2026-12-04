import Foundation
import XCTest
import UsageBarDomain
import UsageBarProviders
@testable import UsageBarRuntime

final class ClaudeDesktopIPCTests: XCTestCase {
    private func makeOutput(termination: ProcessTermination, stdout: String, stderr: String = "") -> SecurityExecutionOutput {
        SecurityExecutionOutput(
            termination: termination,
            stdoutData: Data(stdout.utf8),
            stderr: stderr
        )
    }

    func testUnexpectedStderrRejected() {
        let out = makeOutput(termination: .exit(0), stdout: "{\"kind\":\"success\",\"v\":2,\"windows\":[]}\n", stderr: "warning: something")
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_unexpected_stderr")
        }
    }

    func testEmptyStdoutRejected() {
        let out = makeOutput(termination: .exit(0), stdout: "")
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_empty_stdout")
        }
    }

    func testStdoutCapExceeded() {
        let oversized = String(repeating: " ", count: 4097) + "\n"
        let out = makeOutput(termination: .exit(0), stdout: oversized)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_stdout_too_large")
        }
    }

    func testMissingNewlineRejected() {
        let out = makeOutput(termination: .exit(0), stdout: "{\"kind\":\"success\",\"v\":2,\"windows\":[]}")
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_missing_newline")
        }
    }

    func testMultipleLinesRejected() {
        let out = makeOutput(termination: .exit(0), stdout: "{\"kind\":\"success\",\"v\":2,\"windows\":[]}\n{\"extra\":1}\n")
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_multiple_lines")
        }
    }

    func testNonCanonicalJSONRejected() {
        // Extra whitespace
        let extraWhitespace = "{\n  \"kind\": \"success\",\n  \"v\": 2,\n  \"windows\": []\n}\n"
        let out1 = makeOutput(termination: .exit(0), stdout: extraWhitespace)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out1)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_multiple_lines")
        }

        // Unsorted keys
        let unsorted = "{\"windows\":[],\"v\":2,\"kind\":\"success\"}\n"
        let out2 = makeOutput(termination: .exit(0), stdout: unsorted)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out2)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_noncanonical_json")
        }
    }

    func testVersionCheck() {
        // Version boolean rejected
        let boolVersion = "{\"kind\":\"success\",\"v\":true,\"windows\":[]}\n"
        let outBool = makeOutput(termination: .exit(0), stdout: boolVersion)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(outBool)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_version_type")
        }

        // Unsupported version 1
        let v1 = "{\"kind\":\"success\",\"v\":1,\"windows\":[]}\n"
        let outV1 = makeOutput(termination: .exit(0), stdout: v1)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(outV1)) { error in
            guard case ReadFailure.unsupportedPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_unsupported_version")
        }

        // Unsupported version 3
        let v3 = "{\"kind\":\"success\",\"v\":3,\"windows\":[]}\n"
        let outV3 = makeOutput(termination: .exit(0), stdout: v3)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(outV3)) { error in
            guard case ReadFailure.unsupportedPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_unsupported_version")
        }

        // Floating-point version 2.5 rejected (F12)
        let v2_5 = "{\"kind\":\"success\",\"v\":2.5,\"windows\":[]}\n"
        let outV2_5 = makeOutput(termination: .exit(0), stdout: v2_5)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(outV2_5)) { error in
            guard case ReadFailure.unsupportedPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_unsupported_version")
        }
    }

    func testNonzeroExitSuccessRejected() {
        // Success payload on exit 1 must be rejected, not salvaged
        let successPayload = "{\"kind\":\"success\",\"v\":2,\"windows\":[{\"id\":\"claude.five-hour\",\"reset_unix_seconds\":1770000000,\"used\":46}]}\n"
        let outExit1 = makeOutput(termination: .exit(1), stdout: successPayload)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(outExit1)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_success_on_exit_1")
        }

        // Failure payload on exit 0 must be rejected
        let failurePayload = "{\"kind\":\"failure\",\"reason\":\"missing\",\"v\":2}\n"
        let outExit0 = makeOutput(termination: .exit(0), stdout: failurePayload)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(outExit0)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_failure_on_exit_0")
        }
    }

    func testOtherExitCodesAndSignals() {
        // Exit 124 with empty stdout -> collect deadline transport (F1 real deadline outcome)
        let outExit124Empty = makeOutput(termination: .exit(124), stdout: "")
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(outExit124Empty)) { error in
            guard case ReadFailure.transport(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_collect_deadline")
        }

        // Exit 2 with stderr and empty stdout -> argument rejected
        let outExit2WithStderr = makeOutput(
            termination: .exit(2),
            stdout: "",
            stderr: "Usage: claude-desktop-helper --collect\n"
        )
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(outExit2WithStderr)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_argument_rejected")
        }

        // Exit 13 with empty stdout -> unexpected_exit
        let outExit13 = makeOutput(termination: .exit(13), stdout: "")
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(outExit13)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_unexpected_exit")
        }

        // Signal 9 with empty stdout -> unhandled_signal
        let outSig9 = makeOutput(termination: .unhandledSignal(9), stdout: "")
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(outSig9)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_unhandled_signal")
        }
    }

    func testWindowPayloadValidation() {
        // Non-string window ID rejected
        let nonStringWindow = "{\"kind\":\"success\",\"v\":2,\"windows\":[{\"id\":123,\"reset_unix_seconds\":1770000000,\"used\":46}]}\n"
        let outNonString = makeOutput(termination: .exit(0), stdout: nonStringWindow)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(outNonString)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_window_keys_invalid")
        }

        // Duplicate window ID
        let duplicateWindow = "{\"kind\":\"success\",\"v\":2,\"windows\":[{\"id\":\"claude.five-hour\",\"reset_unix_seconds\":1770000000,\"used\":46},{\"id\":\"claude.five-hour\",\"reset_unix_seconds\":1770000000,\"used\":46}]}\n"
        let outDuplicate = makeOutput(termination: .exit(0), stdout: duplicateWindow)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(outDuplicate)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_duplicate_window_id")
        }

        // Used out of range (> 100)
        let outOfRangeUsed = "{\"kind\":\"success\",\"v\":2,\"windows\":[{\"id\":\"claude.five-hour\",\"reset_unix_seconds\":1770000000,\"used\":100.5}]}\n"
        let outRange = makeOutput(termination: .exit(0), stdout: outOfRangeUsed)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(outRange)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_used_out_of_range")
        }

        // Used negative
        let negativeUsed = "{\"kind\":\"success\",\"v\":2,\"windows\":[{\"id\":\"claude.five-hour\",\"reset_unix_seconds\":1770000000,\"used\":-1}]}\n"
        let outNegative = makeOutput(termination: .exit(0), stdout: negativeUsed)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(outNegative)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_used_out_of_range")
        }
    }

    func testValidSuccessAndFailurePayloads() throws {
        let validSuccess = "{\"kind\":\"success\",\"v\":2,\"windows\":[{\"id\":\"claude.five-hour\",\"reset_unix_seconds\":1770000000,\"used\":46}]}\n"
        let outcomeSuccess = try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(0), stdout: validSuccess))
        guard case .success(let windows, _, _, _, _) = outcomeSuccess else { return XCTFail() }
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows[0].id, "claude.five-hour")
        XCTAssertEqual(windows[0].used, 46.0)
        XCTAssertEqual(windows[0].resetUnixSeconds, 1770000000)

        let validFailure = "{\"kind\":\"failure\",\"reason\":\"expired\",\"v\":2}\n"
        let outcomeFailure = try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(1), stdout: validFailure))
        guard case .failure(let reason, let retry, _) = outcomeFailure else { return XCTFail() }
        XCTAssertEqual(reason, "expired")
        XCTAssertNil(retry)

        let valid429 = "{\"kind\":\"failure\",\"reason\":\"rate_limited\",\"retry_after_unix_seconds\":1770000500,\"v\":2}\n"
        let outcome429 = try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(1), stdout: valid429))
        guard case .failure(let reason429, let retry429, _) = outcome429 else { return XCTFail() }
        XCTAssertEqual(reason429, "rate_limited")
        XCTAssertEqual(retry429, 1770000500)
    }

    // A transport failure's detail is the formatter's own text, so the app accepts exactly what
    // transportDetail(for:) or the four fixed details could produce and nothing else (plan
    // 2026-10-02-claude-failure-detail.md, change 5). One accepted row per formatter branch: a validator that
    // rebuilt only NSURLErrorDomain would reject the POSIX and unknown-domain rows (Fable, plan review F1).
    func testTransportFailureDetail() throws {
        func output(_ payload: [String: Any]) throws -> SecurityExecutionOutput {
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            return makeOutput(termination: .exit(1), stdout: String(decoding: data, as: UTF8.self) + "\n")
        }
        func transportFailure(_ detail: String) -> [String: Any] {
            ["v": 2, "kind": "failure", "reason": "usage_transport", "detail": detail]
        }

        let accepted = [
            UsageHTTPTransportMechanics.transportDetail(for: NSError(domain: NSURLErrorDomain, code: -1009)),
            UsageHTTPTransportMechanics.transportDetail(for: NSError(domain: NSPOSIXErrorDomain, code: 61)),
            UsageHTTPTransportMechanics.transportDetail(for: NSError(domain: "Custom", code: 42)),
            UsageHTTPTransportMechanics.missingResponseDetail,
            UsageHTTPTransportMechanics.bodyTooLargeDetail,
            UsageHTTPTransportMechanics.cancelledDetail,
            UsageHTTPTransportMechanics.unexpectedErrorDetail
        ]
        XCTAssertEqual(accepted[2], "Network request failed: unknown domain (42)")
        for detail in accepted {
            let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(output(transportFailure(detail)))
            XCTAssertEqual(outcome, .failure(reason: "usage_transport", retryAfterUnixSeconds: nil, detail: detail))
        }

        let wrongKeys: [[String: Any]] = [
            ["v": 2, "kind": "failure", "reason": "usage_transport"],
            ["v": 2, "kind": "failure", "reason": "usage_transport", "detail": accepted[0], "extra": 1]
        ]
        for payload in wrongKeys {
            XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(output(payload))) { error in
                XCTAssertEqual(error as? ReadFailure, .invalidPayload("claude_desktop_helper_protocol_unexpected_keys_in_transport_failure"))
            }
        }

        let detailOnAnotherReason: [String: Any] = ["v": 2, "kind": "failure", "reason": "expired", "detail": accepted[0]]
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(output(detailOnAnotherReason))) { error in
            XCTAssertEqual(error as? ReadFailure, .invalidPayload("claude_desktop_helper_protocol_unexpected_keys_in_failure"))
        }

        let rejectedDetails = [
            "secret-marker",
            "Network request failed: offline (-1001)",
            "Network request failed: offline (-1009) x"
        ]
        for detail in rejectedDetails {
            XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(output(transportFailure(detail)))) { error in
                XCTAssertEqual(error as? ReadFailure, .invalidPayload("claude_desktop_helper_protocol_invalid_transport_detail"), detail)
            }
        }
    }

    // A local SQLite failure carries the result code as a number, never text, and the app writes the words
    // (12 Nov 2026). Before then every SQLITE_BUSY, CANTOPEN and IOERR read the same in the log.
    func testSQLiteCodeFailure() throws {
        func output(_ payload: [String: Any]) throws -> SecurityExecutionOutput {
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            return makeOutput(termination: .exit(1), stdout: String(decoding: data, as: UTF8.self) + "\n")
        }
        let reasons = ["sqlite_open_failed", "temp_store_failed", "transaction_failed", "schema_projection_unavailable",
                       "metadata_read_failed", "cookie_read_failed"]
        for reason in reasons {
            let withCode = try ClaudeDesktopIPC.decodeExecutionOutput(output(["v": 2, "kind": "failure", "reason": reason, "sqlite_code": 14]))
            XCTAssertEqual(withCode, .failure(reason: reason, retryAfterUnixSeconds: nil, detail: "SQLite 14"))
            let withoutCode = try ClaudeDesktopIPC.decodeExecutionOutput(output(["v": 2, "kind": "failure", "reason": reason]))
            XCTAssertEqual(withoutCode, .failure(reason: reason, retryAfterUnixSeconds: nil))
        }
        let extended = try ClaudeDesktopIPC.decodeExecutionOutput(output(["v": 2, "kind": "failure", "reason": "sqlite_open_failed", "sqlite_code": 3338]))
        XCTAssertEqual(extended, .failure(reason: "sqlite_open_failed", retryAfterUnixSeconds: nil, detail: "SQLite 3338"))

        let badCodes: [Any] = [true, 14.5, "14", 2_147_483_648, -2_147_483_649]
        for code in badCodes {
            XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(output(["v": 2, "kind": "failure", "reason": "sqlite_open_failed", "sqlite_code": code])), "\(code)") { error in
                XCTAssertEqual(error as? ReadFailure, .invalidPayload("claude_desktop_helper_protocol_invalid_sqlite_code"))
            }
        }
        // A long fraction stays an exact NSDecimalNumber and passes the canonical check. Through doubleValue it read as a
        // whole Int32: 14, and two values just past the range as its ends (Codex HS-1, 12 Nov 2026).
        for code in ["14.000000000000000001", "2147483647.0000000001", "-2147483648.0000000001"] {
            let raw = "{\"kind\":\"failure\",\"reason\":\"sqlite_open_failed\",\"sqlite_code\":\(code),\"v\":2}\n"
            XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(1), stdout: raw)), code) { error in
                XCTAssertEqual(error as? ReadFailure, .invalidPayload("claude_desktop_helper_protocol_invalid_sqlite_code"), code)
            }
        }
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(output(["v": 2, "kind": "failure", "reason": "sqlite_open_failed", "sqlite_code": 14, "extra": 1]))) { error in
            XCTAssertEqual(error as? ReadFailure, .invalidPayload("claude_desktop_helper_protocol_unexpected_keys_in_sqlite_failure"))
        }
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(output(["v": 2, "kind": "failure", "reason": "expired", "sqlite_code": 14]))) { error in
            XCTAssertEqual(error as? ReadFailure, .invalidPayload("claude_desktop_helper_protocol_unexpected_keys_in_failure"))
        }
    }

    func testRunnerErrorMapping() {
        let binNotFound = ClaudeDesktopIPC.mapRunnerError(SecurityProcessError.binaryNotFound(URL(fileURLWithPath: "/bin/missing")))
        XCTAssertEqual(binNotFound, .unavailable(.providerBinaryMissing))

        let spawnFail = ClaudeDesktopIPC.mapRunnerError(SecurityProcessError.spawnFailed(errno: 1))
        XCTAssertEqual(spawnFail, .unavailable(.providerSpawnFailed("claude_desktop_helper_spawn_failed")))

        let timedOut = ClaudeDesktopIPC.mapRunnerError(SecurityProcessError.timedOut(deadline: 15, cleanup: .clean))
        XCTAssertEqual(timedOut, .transport("claude_desktop_helper_runner_timed_out_clean"))

        let outputCap = ClaudeDesktopIPC.mapRunnerError(SecurityProcessError.outputCapExceeded(stream: "stdout", bytes: 5000, cleanup: .clean))
        XCTAssertEqual(outputCap, .invalidPayload("claude_desktop_helper_output_cap_stdout_clean"))

        let outputCapStderr = ClaudeDesktopIPC.mapRunnerError(SecurityProcessError.outputCapExceeded(stream: "stderr", bytes: 5000, cleanup: .clean))
        XCTAssertEqual(outputCapStderr, .invalidPayload("claude_desktop_helper_output_cap_stderr_clean"))

        let outputReadFailed = ClaudeDesktopIPC.mapRunnerError(SecurityProcessError.outputReadFailed(stream: "stdout", errno: 5, cleanup: .clean))
        XCTAssertEqual(outputReadFailed, .transport("claude_desktop_helper_runner_output_read_failed_stdout_clean"))

        // Arbitrary stream must be normalised and not leak raw stream identifier
        let arbitraryCap = ClaudeDesktopIPC.mapRunnerError(SecurityProcessError.outputCapExceeded(stream: "secret-marker", bytes: 5000, cleanup: .clean))
        XCTAssertEqual(arbitraryCap, .invalidPayload("claude_desktop_helper_output_cap_unknown_stream_clean"))
        if case .invalidPayload(let detail) = arbitraryCap {
            XCTAssertFalse(detail.contains("secret-marker"), "Arbitrary stream name must not appear in output token")
        }

        let arbitraryRead = ClaudeDesktopIPC.mapRunnerError(SecurityProcessError.outputReadFailed(stream: "secret-marker", errno: 5, cleanup: .clean))
        XCTAssertEqual(arbitraryRead, .transport("claude_desktop_helper_runner_output_read_failed_unknown_stream_clean"))
        if case .transport(let detail) = arbitraryRead {
            XCTAssertFalse(detail.contains("secret-marker"), "Arbitrary stream name must not appear in output token")
        }

        let closeFail = SecurityRunFailure(
            cause: SecurityProcessError.timedOut(deadline: 15, cleanup: .clean),
            closeFailure: CloseFailure(stage: "teardown", errno: 9)
        )
        let mappedCloseFail = ClaudeDesktopIPC.mapRunnerError(closeFail)
        XCTAssertEqual(mappedCloseFail, .transport("claude_desktop_helper_runner_timed_out_clean_close_failed"))

        let unknown = ClaudeDesktopIPC.mapRunnerError(NSError(domain: "Custom", code: 42))
        XCTAssertEqual(unknown, .transport("claude_desktop_helper_runner_unknown"))
    }

    // MARK: - Test 12: Red first. Helper protocol v2 and scoped window validation
    func testHelperProtocolV2AndScopedWindowValidation() throws {
        let validScopedID = "claude.scoped.0123456789abcdef0123456789abcdef01234567.weekly"
        let validPayload = """
        {"kind":"success","v":2,"windows":[{"id":"claude.five-hour","reset_unix_seconds":1770000000,"used":46},{"id":"\(validScopedID)","pool_display_name":"Fable","reset_unix_seconds":1770000000,"used":31}]}\n
        """
        let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(0), stdout: validPayload))
        guard case .success(let windows, _, _, _, _) = outcome else { return XCTFail("Expected success") }
        XCTAssertEqual(windows.count, 2)
        XCTAssertEqual(windows[0].id, "claude.five-hour")
        XCTAssertNil(windows[0].poolDisplayName)
        XCTAssertEqual(windows[1].id, validScopedID)
        XCTAssertEqual(windows[1].poolDisplayName, "Fable")

        // Rejects v1 -> unsupported_version
        let v1Payload = """
        {"kind":"success","v":1,"windows":[{"id":"claude.five-hour","reset_unix_seconds":1770000000,"used":46}]}\n
        """
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(0), stdout: v1Payload))) { error in
            guard case ReadFailure.unsupportedPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_unsupported_version")
        }

        // Scoped window without pool_display_name -> window_keys_invalid
        let missingScopedName = """
        {"kind":"success","v":2,"windows":[{"id":"claude.five-hour","reset_unix_seconds":1770000000,"used":46},{"id":"\(validScopedID)","reset_unix_seconds":1770000000,"used":31}]}\n
        """
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(0), stdout: missingScopedName))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_window_keys_invalid")
        }

        // Core window with pool_display_name -> window_keys_invalid
        let coreWithName = """
        {"kind":"success","v":2,"windows":[{"id":"claude.five-hour","pool_display_name":"Claude","reset_unix_seconds":1770000000,"used":46}]}\n
        """
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(0), stdout: coreWithName))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_window_keys_invalid")
        }

        // IDs: claude.scoped.ABC.weekly -> unknown_window_id
        let badId1 = """
        {"kind":"success","v":2,"windows":[{"id":"claude.five-hour","reset_unix_seconds":1770000000,"used":46},{"id":"claude.scoped.ABC.weekly","pool_display_name":"Fable","reset_unix_seconds":1770000000,"used":31}]}\n
        """
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(0), stdout: badId1))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_unknown_window_id")
        }

        // 39 hex characters -> unknown_window_id
        let badId2 = """
        {"kind":"success","v":2,"windows":[{"id":"claude.five-hour","reset_unix_seconds":1770000000,"used":46},{"id":"claude.scoped.0123456789abcdef0123456789abcdef0123456.weekly","pool_display_name":"Fable","reset_unix_seconds":1770000000,"used":31}]}\n
        """
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(0), stdout: badId2))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_unknown_window_id")
        }

        // Uppercase hex -> unknown_window_id
        let badId3 = """
        {"kind":"success","v":2,"windows":[{"id":"claude.five-hour","reset_unix_seconds":1770000000,"used":46},{"id":"claude.scoped.0123456789ABCDEF0123456789ABCDEF01234567.weekly","pool_display_name":"Fable","reset_unix_seconds":1770000000,"used":31}]}\n
        """
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(0), stdout: badId3))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_unknown_window_id")
        }

        // 7 windows -> invalid_windows
        let sevenWins = (1...7).map { "{\"id\":\"claude.scoped.0123456789abcdef0123456789abcdef0123456\($0).weekly\",\"pool_display_name\":\"M\($0)\",\"reset_unix_seconds\":1770000000,\"used\":10}" }.joined(separator: ",")
        let sevenPayload = """
        {"kind":"success","v":2,"windows":[\(sevenWins)]}\n
        """
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(0), stdout: sevenPayload))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_windows")
        }

        // Display name with control character -> invalid_pool_display_name
        let ctrlName = """
        {"kind":"success","v":2,"windows":[{"id":"claude.five-hour","reset_unix_seconds":1770000000,"used":46},{"id":"\(validScopedID)","pool_display_name":"Fable\\n","reset_unix_seconds":1770000000,"used":31}]}\n
        """
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(0), stdout: ctrlName))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_pool_display_name")
        }

        // Display name with leading space -> invalid_pool_display_name
        let leadSpaceName = """
        {"kind":"success","v":2,"windows":[{"id":"claude.five-hour","reset_unix_seconds":1770000000,"used":46},{"id":"\(validScopedID)","pool_display_name":" Fable","reset_unix_seconds":1770000000,"used":31}]}\n
        """
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(0), stdout: leadSpaceName))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_pool_display_name")
        }

        // Display name with 81 characters -> invalid_pool_display_name
        let name81 = String(repeating: "a", count: 81)
        let name81Payload = """
        {"kind":"success","v":2,"windows":[{"id":"claude.five-hour","reset_unix_seconds":1770000000,"used":46},{"id":"\(validScopedID)","pool_display_name":"\(name81)","reset_unix_seconds":1770000000,"used":31}]}\n
        """
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(0), stdout: name81Payload))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_pool_display_name")
        }

        // Display name with 129 bytes (43 * 3 = 129 bytes) -> invalid_pool_display_name
        let euro43 = String(repeating: "€", count: 43)
        let euro129Payload = """
        {"kind":"success","v":2,"windows":[{"id":"claude.five-hour","reset_unix_seconds":1770000000,"used":46},{"id":"\(validScopedID)","pool_display_name":"\(euro43)","reset_unix_seconds":1770000000,"used":31}]}\n
        """
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(0), stdout: euro129Payload))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_pool_display_name")
        }

        // Scoped window alone (no core window) -> core_window_missing
        let scopedAlone = """
        {"kind":"success","v":2,"windows":[{"id":"\(validScopedID)","pool_display_name":"Fable","reset_unix_seconds":1770000000,"used":31}]}\n
        """
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(0), stdout: scopedAlone))) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_core_window_missing")
        }
    }

    // MARK: - Cloud Credit IPC Tests

    private func makeCanonicalOutput(creditDict: [String: Any]? = nil, extraRoot: [String: Any] = [:]) throws -> SecurityExecutionOutput {
        var root: [String: Any] = [
            "kind": "success",
            "v": 2,
            "windows": [
                ["id": "claude.five-hour", "reset_unix_seconds": 1770000000, "used": 46]
            ]
        ]
        if let creditDict {
            root["cloud_credit"] = creditDict
        }
        for (k, v) in extraRoot {
            root[k] = v
        }
        var data = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        data.append(0x0A)
        return SecurityExecutionOutput(termination: .exit(0), stdoutData: data, stderr: "")
    }

    func testHelperSuccessWithCreditDecodesToGranted() throws {
        let creditDict: [String: Any] = [
            "limit_dollars": 300,
            "remaining_dollars": 233.33147400000001,
            "expires_unix_seconds": 1793865540,
            "locked": false
        ]
        let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(try makeCanonicalOutput(creditDict: creditDict))
        guard case .success(let windows, let credit, _, _, _) = outcome else { return XCTFail("Expected success") }
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(
            credit,
            .granted(
                limitDollars: 300,
                remainingDollars: 233.33147400000001,
                expiresAt: Date(timeIntervalSince1970: 1793865540),
                locked: false
            )
        )
    }

    func testHelperSuccessWithoutCreditDecodesToNotGranted() throws {
        let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(try makeCanonicalOutput(creditDict: nil))
        guard case .success(let windows, let credit, _, _, _) = outcome else { return XCTFail("Expected success") }
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(credit, CloudCredit.notGranted)
    }

    func testHelperSuccessWithFreeResetsDecodesToAvailable() throws {
        let freeResetsDict: [String: Any] = [
            "expiries_unix_seconds": [1792684800]
        ]
        let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(try makeCanonicalOutput(creditDict: nil, extraRoot: ["free_resets": freeResetsDict]))
        guard case .success(let windows, let credit, let freeResets, _, _) = outcome else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(credit, CloudCredit.notGranted)
        XCTAssertEqual(freeResets, .available(expiries: [Date(timeIntervalSince1970: 1792684800)]))
    }

    func testHelperSuccessWithEmptyFreeResetsDecodesToEmptyAvailable() throws {
        let freeResetsDict: [String: Any] = [
            "expiries_unix_seconds": []
        ]
        let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(try makeCanonicalOutput(creditDict: nil, extraRoot: ["free_resets": freeResetsDict]))
        guard case .success(_, _, let freeResets, _, _) = outcome else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(freeResets, .available(expiries: []))
    }

    func testHelperSuccessWithoutFreeResetsDecodesToNil() throws {
        let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(try makeCanonicalOutput(creditDict: nil))
        guard case .success(_, _, let freeResets, _, _) = outcome else {
            return XCTFail("Expected success")
        }
        XCTAssertNil(freeResets)
    }

    func testHelperSuccessWithUnreadableFreeResetsDecodesAllFixedDetailsAndHTTP() throws {
        var detailsToTest = ClaudeFreeResetsDecoder.fixedDetails
        detailsToTest.insert("HTTP 503")
        detailsToTest.insert("HTTP 429")
        detailsToTest.insert("HTTP 403")

        for detail in detailsToTest {
            let freeResetsDict: [String: Any] = ["unreadable": detail]
            let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(try makeCanonicalOutput(creditDict: nil, extraRoot: ["free_resets": freeResetsDict]))
            guard case .success(_, _, let freeResets, _, _) = outcome else {
                return XCTFail("Expected success for detail: \(detail)")
            }
            XCTAssertEqual(freeResets, .unreadable(detail), "Failed for detail: \(detail)")
        }
    }

    func testHelperSuccessWithUnreadableFreeResetsDecodesTransportDetails() throws {
        let creditDict: [String: Any] = [
            "limit_dollars": 300,
            "remaining_dollars": 233.33147400000001,
            "expires_unix_seconds": 1793865540,
            "locked": false
        ]
        let expectedCredit = CloudCredit.granted(
            limitDollars: 300,
            remainingDollars: 233.33147400000001,
            expiresAt: Date(timeIntervalSince1970: 1793865540),
            locked: false
        )

        let timedOutDetail = UsageHTTPTransportMechanics.transportDetail(for: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
        let offlineDetail = UsageHTTPTransportMechanics.transportDetail(for: NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))

        XCTAssertEqual(offlineDetail, "Network request failed: offline (-1009)")

        let transportDetails = [
            timedOutDetail,
            offlineDetail,
            UsageHTTPTransportMechanics.missingResponseDetail,
            UsageHTTPTransportMechanics.bodyTooLargeDetail,
            UsageHTTPTransportMechanics.cancelledDetail
        ]

        for detail in transportDetails {
            let freeResetsDict: [String: Any] = ["unreadable": detail]
            let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(
                try makeCanonicalOutput(creditDict: creditDict, extraRoot: ["free_resets": freeResetsDict])
            )
            guard case .success(let windows, let credit, let freeResets, _, _) = outcome else {
                return XCTFail("Expected success for transport detail: \(detail)")
            }
            XCTAssertEqual(freeResets, .unreadable(detail), "Failed for transport detail: \(detail)")
            XCTAssertEqual(windows.count, 1)
            XCTAssertEqual(windows[0].id, "claude.five-hour")
            XCTAssertEqual(credit, expectedCredit)
        }
    }

    func testHelperSuccessWithUnreadableHelperOnlyLiterals() throws {
        let helperOnlyLiterals = [
            "Skipped: no five-hour window open",
            "Skipped: five-hour window already closed",
            "Skipped: five-hour window closes within a minute",
            "Skipped: collection time ran short",
            "Request route rejected",
            "Response is not HTTP",
            "Invalid JSON: too deep"
        ]

        for literal in helperOnlyLiterals {
            let freeResetsDict: [String: Any] = ["unreadable": literal]
            let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(try makeCanonicalOutput(creditDict: nil, extraRoot: ["free_resets": freeResetsDict]))
            guard case .success(_, _, let freeResets, _, _) = outcome else {
                return XCTFail("Expected success for literal: \(literal)")
            }
            XCTAssertEqual(freeResets, .unreadable(literal), "Failed for literal: \(literal)")
        }
    }

    func testHelperSuccessRejectsInvalidUnreadableStrings() throws {
        let invalidDetails: [Any] = [
            "Invalid cedar_ember: hacked",
            "HTTP 200",
            "HTTP 5000",
            "HTTP 50",
            "HTTP ５00",
            5
        ]
        for invalid in invalidDetails {
            let freeResetsDict: [String: Any] = ["unreadable": invalid]
            let out = try makeCanonicalOutput(creditDict: nil, extraRoot: ["free_resets": freeResetsDict])
            XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out), "Must reject unreadable \(invalid)") { error in
                guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_free_resets")
            }
        }
    }

    func testHelperSuccessRejectsInvalidFreeResetsObjectStructure() throws {
        let testCases: [Any] = [
            ["unreadable": "HTTP 500", "expiries_unix_seconds": [1792684800]],
            [String: Any](),
            ["expiries_unix_seconds": [1792684800], "extra": "foo"],
            [[1792684800]]
        ]
        for tc in testCases {
            let out = try makeCanonicalOutput(creditDict: nil, extraRoot: ["free_resets": tc])
            XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out)) { error in
                guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_free_resets")
            }
        }
    }

    func testHelperSuccessRejectsInvalidExpiriesUnixSeconds() throws {
        let testCases: [Any] = [
            ["expiries_unix_seconds": "not_an_array"],
            ["expiries_unix_seconds": Array(repeating: 1792684800, count: 21)],
            ["expiries_unix_seconds": [true]],
            ["expiries_unix_seconds": ["1792684800"]]
        ]
        for tc in testCases {
            let out = try makeCanonicalOutput(creditDict: nil, extraRoot: ["free_resets": tc])
            XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out)) { error in
                guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_free_resets")
            }
        }
    }

    func testHelperSuccessWithBothCreditAndFreeResetsAcceptedAndRejectsUnknownRoot() throws {
        let creditDict: [String: Any] = [
            "limit_dollars": 300,
            "remaining_dollars": 100,
            "expires_unix_seconds": 1793865540,
            "locked": false
        ]
        let freeResetsDict: [String: Any] = [
            "expiries_unix_seconds": [1792684800]
        ]
        let outAccepted = try makeCanonicalOutput(creditDict: creditDict, extraRoot: ["free_resets": freeResetsDict])
        let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(outAccepted)
        guard case .success(let windows, let credit, let freeResets, _, _) = outcome else {
            return XCTFail("Expected success when both credit and free_resets are present")
        }
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(
            credit,
            .granted(
                limitDollars: 300,
                remainingDollars: 100,
                expiresAt: Date(timeIntervalSince1970: 1793865540),
                locked: false
            )
        )
        XCTAssertEqual(freeResets, .available(expiries: [Date(timeIntervalSince1970: 1792684800)]))

        let outRejected = try makeCanonicalOutput(creditDict: creditDict, extraRoot: ["free_resets": freeResetsDict, "unknown": 1])
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(outRejected)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_unexpected_keys")
        }
    }

    func testHelperSuccessWithMonthlySpendAndPurchasedCredit() throws {
        let spendDict: [String: Any] = [
            "used_minor_units": 847,
            "limit_minor_units": 3500,
            "decimal_places": 2,
            "currency": "AUD"
        ]
        let balanceDict: [String: Any] = [
            "minor_units": 5492,
            "exponent": 2,
            "currency": "AUD"
        ]
        let out = try makeCanonicalOutput(creditDict: nil, extraRoot: [
            "monthly_spend": spendDict,
            "purchased_credit": balanceDict
        ])
        let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(out)
        guard case .success(let windows, let credit, let freeResets, let spend, let balance) = outcome else {
            return XCTFail("Expected .success with monthlySpend and purchasedCredit")
        }
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(credit, CloudCredit.notGranted)
        XCTAssertNil(freeResets)
        XCTAssertEqual(spend, MonthlySpend.on(usedMinorUnits: 847, limitMinorUnits: 3500, decimalPlaces: 2, currency: "AUD"))
        XCTAssertEqual(balance, PurchasedCredit.balance(minorUnits: 5492, exponent: 2, currency: "AUD"))
    }


    func testHelperSuccessRejectsExtraKeyInCloudCredit() throws {
        let creditDict: [String: Any] = [
            "limit_dollars": 300,
            "remaining_dollars": 100,
            "expires_unix_seconds": 1793865540,
            "locked": false,
            "extra": "val"
        ]
        let out = try makeCanonicalOutput(creditDict: creditDict)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_cloud_credit")
        }
    }

    func testHelperSuccessRejectsMissingKeyInCloudCredit() throws {
        let creditDict: [String: Any] = [
            "limit_dollars": 300,
            "remaining_dollars": 100,
            "expires_unix_seconds": 1793865540
        ]
        let out = try makeCanonicalOutput(creditDict: creditDict)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_cloud_credit")
        }
    }

    func testHelperSuccessRejectsLockedAsNumber() throws {
        let creditDict: [String: Any] = [
            "limit_dollars": 300,
            "remaining_dollars": 100,
            "expires_unix_seconds": 1793865540,
            "locked": 1
        ]
        let out = try makeCanonicalOutput(creditDict: creditDict)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_cloud_credit")
        }
    }

    func testHelperSuccessRejectsAmountAsBoolean() throws {
        let creditDict: [String: Any] = [
            "limit_dollars": true,
            "remaining_dollars": 100,
            "expires_unix_seconds": 1793865540,
            "locked": false
        ]
        let out = try makeCanonicalOutput(creditDict: creditDict)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_cloud_credit")
        }
    }

    func testHelperSuccessRejectsRemainingAboveLimit() throws {
        let creditDict: [String: Any] = [
            "limit_dollars": 300,
            "remaining_dollars": 300.01,
            "expires_unix_seconds": 1793865540,
            "locked": false
        ]
        let out = try makeCanonicalOutput(creditDict: creditDict)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_cloud_credit")
        }
    }

    func testHelperSuccessRejectsLimitAboveCap() throws {
        let creditDict: [String: Any] = [
            "limit_dollars": 1000000.01,
            "remaining_dollars": 100,
            "expires_unix_seconds": 1793865540,
            "locked": false
        ]
        let out = try makeCanonicalOutput(creditDict: creditDict)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_cloud_credit")
        }
    }

    func testHelperSuccessRejectsBooleanExpiry() throws {
        let creditDict: [String: Any] = [
            "limit_dollars": 300,
            "remaining_dollars": 100,
            "expires_unix_seconds": true,
            "locked": false
        ]
        let out = try makeCanonicalOutput(creditDict: creditDict)
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_cloud_credit")
        }
    }

    func testHelperSuccessRejectsExtraRootKeyBesideCloudCredit() throws {
        let creditDict: [String: Any] = [
            "limit_dollars": 300,
            "remaining_dollars": 100,
            "expires_unix_seconds": 1793865540,
            "locked": false
        ]
        let out = try makeCanonicalOutput(creditDict: creditDict, extraRoot: ["extra_root_key": "val"])
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_unexpected_keys")
        }
    }

    func testWorstCaseSizeWithAdmissibleNamesAndCreditFitsAndDecodes() throws {
        // 6 windows: 2 core, 4 scoped with admissible names (64 "/" and 16 four-byte emoji = 80 characters, 128 bytes)
        let name = String(repeating: "/", count: 64) + String(repeating: "\u{1D509}", count: 16)
        XCTAssertEqual(name.count, 80)
        XCTAssertEqual(name.utf8.count, 128)

        var windows: [[String: Any]] = [
            ["id": "claude.five-hour", "reset_unix_seconds": 1770000000, "used": 46],
            ["id": "claude.seven-day", "reset_unix_seconds": 1770000000, "used": 50]
        ]
        for i in 1...4 {
            let hex = String(repeating: "\(i)", count: 40)
            let scopedID = "claude.scoped.\(hex).weekly"
            windows.append([
                "id": scopedID,
                "pool_display_name": name,
                "reset_unix_seconds": 1770000000,
                "used": 30 + i
            ])
        }

        let credit: [String: Any] = [
            "limit_dollars": 1000000.0,
            "remaining_dollars": 1000000.0,
            "expires_unix_seconds": 1793865540.0,
            "locked": false
        ]

        let expiries = (0..<20).map { Double(1792684800 + $0) + 0.1234567 }
        let freeResets: [String: Any] = [
            "expiries_unix_seconds": expiries
        ]

        let monthlySpend: [String: Any] = [
            "used_minor_units": 1000000000,
            "limit_minor_units": 1000000000,
            "decimal_places": 4,
            "currency": "AUD"
        ]
        let purchasedCredit: [String: Any] = [
            "minor_units": 1000000000,
            "exponent": 4,
            "currency": "AUD"
        ]

        let root: [String: Any] = [
            "kind": "success",
            "v": 2,
            "windows": windows,
            "cloud_credit": credit,
            "free_resets": freeResets,
            "monthly_spend": monthlySpend,
            "purchased_credit": purchasedCredit
        ]

        var data = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        data.append(0x0A) // newline

        XCTAssertLessThanOrEqual(data.count, 4096, "Serialized payload with credit, 20 free resets, monthly spend and purchased credit must fit in 4,096 bytes")

        let output = SecurityExecutionOutput(termination: .exit(0), stdoutData: data, stderr: "")
        let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(output)
        guard case .success(let decodedWindows, let decodedCredit, let decodedFreeResets, let decodedSpend, let decodedBalance) = outcome else {
            return XCTFail("Expected successful decoding")
        }
        XCTAssertEqual(decodedWindows.count, 6)
        XCTAssertEqual(
            decodedCredit,
            .granted(
                limitDollars: 1000000,
                remainingDollars: 1000000,
                expiresAt: Date(timeIntervalSince1970: 1793865540),
                locked: false
            )
        )
        guard case .available(let dates)? = decodedFreeResets else {
            return XCTFail("Expected available free resets")
        }
        XCTAssertEqual(dates.count, 20)
        XCTAssertEqual(
            decodedSpend,
            MonthlySpend.on(usedMinorUnits: 1000000000, limitMinorUnits: 1000000000, decimalPlaces: 4, currency: "AUD")
        )
        XCTAssertEqual(
            decodedBalance,
            PurchasedCredit.balance(minorUnits: 1000000000, exponent: 4, currency: "AUD")
        )
    }

    func testHelperSuccessMonthlySpendOff() throws {
        let out = try makeCanonicalOutput(creditDict: nil, extraRoot: [
            "monthly_spend": ["off": true]
        ])
        let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(out)
        guard case .success(_, _, _, let spend, let balance) = outcome else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(spend, MonthlySpend.off)
        XCTAssertNil(balance)
    }

    // Fable F5 (13 Oct): a line with no monthly_spend key decodes as nil, so an OAuth-era or older helper line keeps its
    // meaning (plan v1.3.2, Design 7).
    func testHelperSuccessWithoutMonthlySpendDecodesToNil() throws {
        let out = try makeCanonicalOutput(creditDict: nil, extraRoot: [
            "purchased_credit": ["minor_units": 5492, "exponent": 2, "currency": "AUD"]
        ])
        guard case .success(_, _, _, let spend, let balance) = try ClaudeDesktopIPC.decodeExecutionOutput(out) else {
            return XCTFail("Expected success")
        }
        XCTAssertNil(spend)
        XCTAssertEqual(balance, .balance(minorUnits: 5492, exponent: 2, currency: "AUD"))
    }

    func testHelperSuccessRejectsInvalidMonthlySpendShapes() throws {
        let invalidCases: [Any] = [
            "not_an_object",
            123,
            [1, 2],
            ["off": false],
            ["off": true, "extra": 1],
            ["off": 1],
            ["used_minor_units": 847],
            ["limit_minor_units": 3500],
            ["used_minor_units": 847, "limit_minor_units": 3500, "decimal_places": 2],
            ["used_minor_units": -1, "limit_minor_units": 3500, "decimal_places": 2, "currency": "AUD"],
            ["used_minor_units": 847, "limit_minor_units": -1, "decimal_places": 2, "currency": "AUD"],
            ["used_minor_units": 847, "limit_minor_units": 3500, "decimal_places": -1, "currency": "AUD"],
            ["used_minor_units": 847, "limit_minor_units": 3500, "decimal_places": 5, "currency": "AUD"],
            ["used_minor_units": 1000000001, "limit_minor_units": 3500, "decimal_places": 2, "currency": "AUD"],
            ["used_minor_units": 847, "limit_minor_units": 1000000001, "decimal_places": 2, "currency": "AUD"],
            ["used_minor_units": 847, "limit_minor_units": 3500, "decimal_places": 2, "currency": "aud"],
            ["used_minor_units": 847, "limit_minor_units": 3500, "decimal_places": 2, "currency": "AUDD"],
            ["used_minor_units": 847, "limit_minor_units": 3500, "decimal_places": 2, "currency": 123],
            ["used_minor_units": 847.5, "limit_minor_units": 3500, "decimal_places": 2, "currency": "AUD"],
            ["used_minor_units": 847, "limit_minor_units": 3500.5, "decimal_places": 2, "currency": "AUD"],
            ["used_minor_units": 847, "limit_minor_units": 3500, "decimal_places": 2.5, "currency": "AUD"],
            ["used_minor_units": 847, "limit_minor_units": 3500, "decimal_places": 2, "currency": "AUD", "extra": 1],
            ["used_minor_units": true, "limit_minor_units": 3500, "decimal_places": 2, "currency": "AUD"],
            ["used_minor_units": 847, "limit_minor_units": true, "decimal_places": 2, "currency": "AUD"],
            ["used_minor_units": 847, "limit_minor_units": 3500, "decimal_places": true, "currency": "AUD"]
        ]

        for tc in invalidCases {
            let out = try makeCanonicalOutput(creditDict: nil, extraRoot: ["monthly_spend": tc])
            XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out), "Failed for case: \(tc)") { error in
                guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_monthly_spend")
            }
        }
    }

    func testHelperSuccessPurchasedCreditUnreadableFamiliesAcceptedAndOutsideRejected() throws {
        // 1. Accepted from each family: fixedDetails, HTTP, transport
        var acceptedDetails = ClaudePurchasedCreditDecoder.fixedDetails
        acceptedDetails.insert("HTTP 503")
        acceptedDetails.insert("HTTP 429")
        acceptedDetails.insert("HTTP 403")
        acceptedDetails.insert("Network request failed: offline (-1009)")
        acceptedDetails.insert(UsageHTTPTransportMechanics.missingResponseDetail)

        for detail in acceptedDetails {
            let out = try makeCanonicalOutput(creditDict: nil, extraRoot: [
                "purchased_credit": ["unreadable": detail]
            ])
            let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(out)
            guard case .success(_, _, _, _, let balance) = outcome else {
                return XCTFail("Expected success for unreadable detail: \(detail)")
            }
            XCTAssertEqual(balance, PurchasedCredit.unreadable(detail), "Failed for detail: \(detail)")
        }

        // 2. Rejected outside families: "hacked", "HTTP 200", "HTTP 5000"
        let rejectedDetails: [Any] = [
            "Invalid balance: hacked",
            "HTTP 200",
            "HTTP 5000",
            "HTTP 50",
            5
        ]
        for detail in rejectedDetails {
            let out = try makeCanonicalOutput(creditDict: nil, extraRoot: [
                "purchased_credit": ["unreadable": detail]
            ])
            XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out), "Must reject unreadable \(detail)") { error in
                guard case ReadFailure.invalidPayload(let errDetail) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(errDetail, "claude_desktop_helper_protocol_invalid_purchased_credit")
            }
        }
    }

    func testHelperSuccessRejectsInvalidPurchasedCreditShapes() throws {
        let invalidCases: [Any] = [
            "not_an_object",
            123,
            [1, 2],
            ["unreadable": "HTTP 500", "minor_units": 100],
            ["minor_units": 5492],
            ["minor_units": 5492, "exponent": 2],
            ["minor_units": -1, "exponent": 2, "currency": "AUD"],
            ["minor_units": 1000000001, "exponent": 2, "currency": "AUD"],
            ["minor_units": 5492, "exponent": -1, "currency": "AUD"],
            ["minor_units": 5492, "exponent": 5, "currency": "AUD"],
            ["minor_units": 5492, "exponent": 2, "currency": "aud"],
            ["minor_units": 5492, "exponent": 2, "currency": "AUDD"],
            ["minor_units": 5492, "exponent": 2, "currency": 123],
            ["minor_units": 5492.5, "exponent": 2, "currency": "AUD"],
            ["minor_units": 5492, "exponent": 2.5, "currency": "AUD"],
            ["minor_units": 5492, "exponent": 2, "currency": "AUD", "extra": 1],
            ["minor_units": true, "exponent": 2, "currency": "AUD"],
            ["minor_units": 5492, "exponent": true, "currency": "AUD"]
        ]

        for tc in invalidCases {
            let out = try makeCanonicalOutput(creditDict: nil, extraRoot: ["purchased_credit": tc])
            XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out), "Failed for case: \(tc)") { error in
                guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(detail, "claude_desktop_helper_protocol_invalid_purchased_credit")
            }
        }
    }

    // Codex P2 on PR #14 (inline comment 4271095243, 14 Oct 2026). JSONSerialization keeps a long fraction as an exact
    // NSDecimalNumber, which re-encodes byte for byte and so passes the canonical check. The old check rounded it through
    // doubleValue, then intValue wrapped it: 847.000000000000000001 read as -1, 3500.000000000000000001 as -4 and
    // 2.000000000000000000001 as 0 (scratch/claude-prepaid-credits-2026-10-12/fix-p2d/probe.log and small.log; the
    // first two re-measured with stand-in figures, scratch/going-public-2026-12-01/intvalue-wrap-remeasure.md). The
    // lines are written by hand because a Swift Double cannot carry these tokens through makeCanonicalOutput.
    func testHelperSuccessRejectsFractionInWholeNumberFields() throws {
        func line(_ field: String) -> String {
            "{\"kind\":\"success\",\(field),\"v\":2,\"windows\":[{\"id\":\"claude.five-hour\",\"reset_unix_seconds\":1770000000,\"used\":46}]}\n"
        }
        // The same line with whole numbers decodes, so each rejection below is the field's and not the line's shape.
        let plain = try ClaudeDesktopIPC.decodeExecutionOutput(makeOutput(termination: .exit(0), stdout: line(
            "\"monthly_spend\":{\"currency\":\"AUD\",\"decimal_places\":2,\"limit_minor_units\":3500,\"used_minor_units\":847}")))
        guard case .success(_, _, _, let spend, _) = plain else { return XCTFail("Expected .success, got \(plain)") }
        XCTAssertEqual(spend, .on(usedMinorUnits: 847, limitMinorUnits: 3500, decimalPlaces: 2, currency: "AUD"))

        let spendDetail = "claude_desktop_helper_protocol_invalid_monthly_spend"
        let creditDetail = "claude_desktop_helper_protocol_invalid_purchased_credit"
        let cases: [(field: String, detail: String)] = [
            ("\"monthly_spend\":{\"currency\":\"AUD\",\"decimal_places\":2,\"limit_minor_units\":3500,\"used_minor_units\":847.000000000000000001}", spendDetail),
            ("\"monthly_spend\":{\"currency\":\"AUD\",\"decimal_places\":2,\"limit_minor_units\":3500.000000000000000001,\"used_minor_units\":847}", spendDetail),
            ("\"monthly_spend\":{\"currency\":\"AUD\",\"decimal_places\":2.000000000000000000001,\"limit_minor_units\":3500,\"used_minor_units\":847}", spendDetail),
            ("\"purchased_credit\":{\"currency\":\"AUD\",\"exponent\":2,\"minor_units\":847.000000000000000001}", creditDetail),
            ("\"purchased_credit\":{\"currency\":\"AUD\",\"exponent\":2.000000000000000000001,\"minor_units\":5492}", creditDetail),
            // A shorter fraction parses as a Double, re-encodes as 847 and is refused by the canonical check, so it
            // never reaches the whole-number check (fix-p2d/canon.log).
            ("\"monthly_spend\":{\"currency\":\"AUD\",\"decimal_places\":2,\"limit_minor_units\":3500,\"used_minor_units\":847.00000000000001}",
             "claude_desktop_helper_protocol_noncanonical_json")
        ]
        for c in cases {
            let out = makeOutput(termination: .exit(0), stdout: line(c.field))
            XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(out), c.field) { error in
                guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(detail, c.detail, c.field)
            }
        }
    }
}
