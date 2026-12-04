import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

private final class ThreadSafeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func incrementAndGet() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}

private final class ThreadSafeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func setTrue() {
        lock.lock()
        defer { lock.unlock() }
        flag = true
    }
    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

final class DarwinProcessEnumeratorTests: XCTestCase {

    // Helper to construct KERN_PROCARGS2 byte buffers
    private func makeProcArgsBuffer(execPath: String, args: [String], env: [String] = []) -> Data {
        var data = Data()
        var argc = Int32(args.count).littleEndian
        data.append(Data(bytes: &argc, count: MemoryLayout<Int32>.size))

        // Executable path followed by null
        data.append(Data(execPath.utf8))
        data.append(0)

        // Trailing padding nulls after executable path (e.g. alignment)
        data.append(contentsOf: [0, 0, 0])

        // Args, each null terminated
        for arg in args {
            data.append(Data(arg.utf8))
            data.append(0)
        }

        // Env vars, each null terminated
        for e in env {
            data.append(Data(e.utf8))
            data.append(0)
        }

        return data
    }

    // MARK: - Argv CSRF Token Extraction Tests

    func testExtractsCSRFTokenSeparateFlagForm() throws {
        let buffer = makeProcArgsBuffer(
            execPath: "/bin/language_server",
            args: ["language_server", "--csrf_token", "secret_token_123", "--port", "5000"]
        )

        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        let secret = try enumerator.secretFlag(.csrfToken, for: handle)

        XCTAssertNotNil(secret)
        XCTAssertEqual(secret?.reveal(), "secret_token_123")
    }

    func testExtractsCSRFTokenEqualFlagForm() throws {
        let buffer = makeProcArgsBuffer(
            execPath: "/bin/language_server",
            args: ["language_server", "--csrf_token=secret_token_456", "--other_arg"]
        )

        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        let secret = try enumerator.secretFlag(.csrfToken, for: handle)

        XCTAssertNotNil(secret)
        XCTAssertEqual(secret?.reveal(), "secret_token_456")
    }

    func testIgnoresSimilarPrefixFlags() throws {
        let buffer = makeProcArgsBuffer(
            execPath: "/bin/language_server",
            args: ["language_server", "--csrf_token_extra=foo", "--not_csrf_token", "bar"]
        )

        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        let secret = try enumerator.secretFlag(.csrfToken, for: handle)

        XCTAssertNil(secret, "Similar prefix flags must not match")
    }

    func testTokenWithSimilarPrefixIsAccepted() throws {
        let buffer = makeProcArgsBuffer(
            execPath: "/bin/language_server",
            args: ["language_server", "--csrf_token", "--csrf_tokenizer-value-123"]
        )

        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        let secret = try enumerator.secretFlag(.csrfToken, for: handle)
        XCTAssertEqual(secret?.reveal(), "--csrf_tokenizer-value-123")
    }

    func testIgnoresCSRFTokenInEnvironmentVariables() throws {
        let buffer = makeProcArgsBuffer(
            execPath: "/bin/language_server",
            args: ["language_server", "--some_flag", "val"],
            env: ["FAKE_ENV=1", "--csrf_token=ENV_SECRET_TOKEN", "ANOTHER_ENV=2"]
        )

        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        let secret = try enumerator.secretFlag(.csrfToken, for: handle)

        XCTAssertNil(secret, "Must stop after argc and ignore environment data")
    }

    func testDuplicateFlagSeparateFormThrowsDuplicateFlag() throws {
        let buffer = makeProcArgsBuffer(
            execPath: "/bin/language_server",
            args: ["language_server", "--csrf_token", "tok1", "--csrf_token", "tok2"]
        )

        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        XCTAssertThrowsError(try enumerator.secretFlag(.csrfToken, for: handle)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .duplicateFlag)
        }
    }

    func testDuplicateFlagEqualFormThrowsDuplicateFlag() throws {
        let buffer = makeProcArgsBuffer(
            execPath: "/bin/language_server",
            args: ["language_server", "--csrf_token=tok1", "--csrf_token=tok2"]
        )

        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        XCTAssertThrowsError(try enumerator.secretFlag(.csrfToken, for: handle)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .duplicateFlag)
        }
    }

    func testDuplicateFlagMixedFormThrowsDuplicateFlag() throws {
        let buffer = makeProcArgsBuffer(
            execPath: "/bin/language_server",
            args: ["language_server", "--csrf_token=tok1", "--csrf_token", "tok2"]
        )

        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        XCTAssertThrowsError(try enumerator.secretFlag(.csrfToken, for: handle)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .duplicateFlag)
        }
    }

    func testReverseMixedDuplicateCSRFFormThrowsMalformedArguments() throws {
        let buffer = makeProcArgsBuffer(
            execPath: "/bin/language_server",
            args: ["language_server", "--csrf_token", "--csrf_token=second"]
        )

        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        XCTAssertThrowsError(try enumerator.secretFlag(.csrfToken, for: handle)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .malformedArguments)
        }
    }

    func testAdjacentSeparateCSRFFlagsThrowsMalformedArguments() throws {
        let buffer = makeProcArgsBuffer(
            execPath: "/bin/language_server",
            args: ["language_server", "--csrf_token", "--csrf_token"]
        )

        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        XCTAssertThrowsError(try enumerator.secretFlag(.csrfToken, for: handle)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .malformedArguments)
        }
    }

    func testMissingSeparateValueThrowsMalformedArguments() throws {
        let buffer = makeProcArgsBuffer(
            execPath: "/bin/language_server",
            args: ["language_server", "--csrf_token"] // last argument, no value
        )

        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        XCTAssertThrowsError(try enumerator.secretFlag(.csrfToken, for: handle)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .malformedArguments)
        }
    }

    func testEmptySeparateValueThrowsMalformedArguments() throws {
        let buffer = makeProcArgsBuffer(
            execPath: "/bin/language_server",
            args: ["language_server", "--csrf_token", ""]
        )

        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        XCTAssertThrowsError(try enumerator.secretFlag(.csrfToken, for: handle)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .malformedArguments)
        }
    }

    func testEmptyEqualValueThrowsMalformedArguments() throws {
        let buffer = makeProcArgsBuffer(
            execPath: "/bin/language_server",
            args: ["language_server", "--csrf_token="]
        )

        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        XCTAssertThrowsError(try enumerator.secretFlag(.csrfToken, for: handle)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .malformedArguments)
        }
    }

    func testTruncatedBufferThrowsMalformedArguments() throws {
        // Less than 4 bytes
        let shortBuffer = Data([1, 2])
        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in shortBuffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        XCTAssertThrowsError(try enumerator.secretFlag(.csrfToken, for: handle)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .malformedArguments)
        }
    }

    func testBufferMissingTerminatingNullThrowsMalformedArguments() throws {
        var data = Data()
        var argc = Int32(1).littleEndian
        data.append(Data(bytes: &argc, count: MemoryLayout<Int32>.size))
        data.append(Data("no_null_byte".utf8)) // No null terminator
        let buffer = data

        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        XCTAssertThrowsError(try enumerator.secretFlag(.csrfToken, for: handle)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .malformedArguments)
        }
    }

    func testSysctlProcessGoneThrowsProcessGone() throws {
        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in throw ProcessInspectionError.processGone }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        XCTAssertThrowsError(try enumerator.secretFlag(.csrfToken, for: handle)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .processGone)
        }
    }

    func testSecretFlagRejectsStaleHandleBeforeSysctlRead() throws {
        let staleDate = Date(timeIntervalSince1970: 1700000999.0005) // Mismatched start time

        let sysctlCalledBox = ThreadSafeFlag()
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in
                sysctlCalledBox.setTrue()
                return Data()
            }
        )

        let handle = ProcessHandle(pid: 100, startTime: staleDate, startTimeMicros: 1_000_000_000, executablePath: "/bin/language_server")
        XCTAssertThrowsError(try enumerator.secretFlag(.csrfToken, for: handle)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .processGone)
        }
        XCTAssertFalse(sysctlCalledBox.value, "Must not read sysctl for stale handle")
    }

    func testSecretFlagRejectsWhenProcessDiesDuringSysctlRead() throws {
        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let bsdCounter = ThreadSafeCounter()
        let buffer = makeProcArgsBuffer(
            execPath: "/bin/language_server",
            args: ["language_server", "--csrf_token", "secret123"]
        )

        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in
                let count = bsdCounter.incrementAndGet()
                if count == 1 {
                    // Pre-read: alive
                    return (sec: 1700000100, usec: 500)
                } else {
                    // Post-read: process died / start time changed
                    return (sec: 1700000999, usec: 500)
                }
            },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        XCTAssertThrowsError(try enumerator.secretFlag(.csrfToken, for: handle)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .processGone)
        }
    }

    // MARK: - Process Enumeration Tests

    func testRawProcListPIDsConversionConsumesExactCountWithoutDividingByFour() throws {
        let rawFn: DarwinProcessEnumerator.RawProcListPIDs = { buffer, bufferSize in
            if let buffer {
                let pids: [Int32] = [101, 102, 103, 104, 105, 106, 107, 108]
                for (i, p) in pids.enumerated() {
                    buffer[i] = p
                }
                return Int32(pids.count)
            }
            return 8
        }
        let result = try DarwinProcessEnumerator.runPIDs(rawProcList: rawFn)
        XCTAssertEqual(result, [101, 102, 103, 104, 105, 106, 107, 108])
        XCTAssertEqual(result.count, 8, "Must retain all 8 PIDs from count, not 8 / 4 = 2")
    }

    func testProcessesReturnsMatchingExecutableSortedByPID() throws {
        let targetPath = "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
        let pids: [Int32] = [300, 100, 200, 400]

        let paths: [Int32: String] = [
            100: targetPath,
            200: targetPath,
            300: targetPath,
            400: "/Applications/OtherApp.app/Contents/MacOS/other"
        ]

        let dates: [Int32: (sec: time_t, usec: Int32)] = [
            100: (sec: 1700000100, usec: 500),
            200: (sec: 1700000200, usec: 600),
            300: (sec: 1700000300, usec: 700),
            400: (sec: 1700000400, usec: 800)
        ]

        let enumerator = DarwinProcessEnumerator(
            pidsRunner: { pids },
            pidPathRunner: { paths[$0] ?? "" },
            bsdInfoRunner: { dates[$0] }
        )

        let handles = try enumerator.processes(matchingExecutable: targetPath)
        XCTAssertEqual(handles.count, 3)
        XCTAssertEqual(handles.map(\.pid), [100, 200, 300], "Must be sorted deterministically by PID")
        XCTAssertEqual(handles[0].executablePath, targetPath)
        XCTAssertEqual(handles[0].startTime, Date(timeIntervalSince1970: 1700000100.0005))
    }

    func testProcessesEnumerationFailureThrowsEnumerationFailed() throws {
        let enumerator = DarwinProcessEnumerator(
            pidsRunner: { throw ProcessInspectionError.enumerationFailed("proc_listallpids error") }
        )

        XCTAssertThrowsError(try enumerator.processes(matchingExecutable: "/bin/ls")) { error in
            guard case ProcessInspectionError.enumerationFailed = error else {
                XCTFail("Expected enumerationFailed, got \(error)")
                return
            }
        }
    }

    func testRunPIDPathThrowsProcessGoneOnESRCHReturnsEmptyOnENOENTAndThrowsOnOtherErrno() throws {
        // ESRCH throws processGone. A zombie answers ESRCH here (pid 70803, 2026-09-17), and so does
        // a pid that exited between listallpids and this call. Neither may be folded into "", which
        // makes the pid a rename candidate and hands it to KERN_PROCARGS2 — which answers EINVAL for
        // a gone pid and failed the whole scan. The caller corroborates with proc_pidinfo.
        XCTAssertThrowsError(try DarwinProcessEnumerator.runPIDPath(pid: 123) { _, _, _ in
            errno = ESRCH
            return 0
        }) { error in
            guard case ProcessInspectionError.processGone = error else {
                XCTFail("Expected processGone, got \(error)")
                return
            }
        }

        // ENOENT returns ""
        let enoentPath = try DarwinProcessEnumerator.runPIDPath(pid: 123) { _, _, _ in
            errno = ENOENT
            return 0
        }
        XCTAssertEqual(enoentPath, "")

        // EPERM throws enumerationFailed
        XCTAssertThrowsError(try DarwinProcessEnumerator.runPIDPath(pid: 123) { _, _, _ in
            errno = EPERM
            return -1
        }) { error in
            guard case ProcessInspectionError.enumerationFailed = error else {
                XCTFail("Expected enumerationFailed, got \(error)")
                return
            }
        }

        // Unexpected errno (EIO) throws enumerationFailed
        XCTAssertThrowsError(try DarwinProcessEnumerator.runPIDPath(pid: 123) { _, _, _ in
            errno = EIO
            return -1
        }) { error in
            guard case ProcessInspectionError.enumerationFailed = error else {
                XCTFail("Expected enumerationFailed, got \(error)")
                return
            }
        }
    }

    // MARK: - Task 6: proc_pidpath ENOENT Handling & Errno Regression Tests

    func testProcessesScanContinuesPastENOENTOnUnrelatedProcess() throws {
        // Pins DarwinProcessEnumerator.swift:252 (capturedErrno == ENOENT returning "")
        // Regression test: Unrelated live processes whose binary was deleted (e.g. Sparkle staging)
        // return ENOENT from proc_pidpath. This must not abort the scan for matching processes.
        let targetPath = "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
        let pids: [Int32] = [100, 200]

        let unrelatedArgs = makeProcArgsBuffer(execPath: "/Applications/OtherApp.app/Contents/MacOS/other", args: ["other"])
        let enumerator = DarwinProcessEnumerator(
            pidsRunner: { pids },
            pidPathRunner: { pid in
                try DarwinProcessEnumerator.runPIDPath(pid: pid) { p, buf, len in
                    if p == 100 {
                        // Unrelated process with deleted binary returns ENOENT
                        errno = ENOENT
                        return 0
                    } else if p == 200 {
                        // Matching target process
                        let cStr = targetPath.utf8CString
                        cStr.withUnsafeBufferPointer { ptr in
                            _ = memcpy(buf, ptr.baseAddress!, min(Int(len), ptr.count))
                        }
                        return Int32(cStr.count - 1)
                    }
                    errno = ESRCH
                    return 0
                }
            },
            bsdInfoRunner: { pid in
                guard pid == 200 else { return nil }
                return (sec: 1700000100, usec: 500)
            },
            sysctlArgsRunner: { _ in unrelatedArgs }
        )

        let matches = try enumerator.processes(matchingExecutable: targetPath)
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches.first?.pid, 200)
        XCTAssertEqual(matches.first?.executablePath, targetPath)
    }

    func testProcessesScanThrowsPermissionDeniedOnEPERM() throws {
        // Pins DarwinProcessEnumerator.swift:255 (capturedErrno == EPERM)
        let targetPath = "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
        let pids: [Int32] = [100]

        let enumerator = DarwinProcessEnumerator(
            pidsRunner: { pids },
            pidPathRunner: { pid in
                try DarwinProcessEnumerator.runPIDPath(pid: pid) { p, _, _ in
                    errno = EPERM
                    return 0
                }
            },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) }
        )

        XCTAssertThrowsError(try enumerator.processes(matchingExecutable: targetPath)) { error in
            guard case ProcessInspectionError.enumerationFailed(let msg) = error else {
                XCTFail("Expected enumerationFailed, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("permission denied for pid 100"), "Expected permission denied message, got \(msg)")
        }
    }

    func testProcessesScanThrowsEnumerationFailedOnArbitraryErrno() throws {
        // Pins DarwinProcessEnumerator.swift:258 (fatal on other errnos like EINVAL)
        let targetPath = "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
        let pids: [Int32] = [100]

        let enumerator = DarwinProcessEnumerator(
            pidsRunner: { pids },
            pidPathRunner: { pid in
                try DarwinProcessEnumerator.runPIDPath(pid: pid) { p, _, _ in
                    errno = EINVAL
                    return 0
                }
            },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) }
        )

        XCTAssertThrowsError(try enumerator.processes(matchingExecutable: targetPath)) { error in
            guard case ProcessInspectionError.enumerationFailed(let msg) = error else {
                XCTFail("Expected enumerationFailed, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("proc_pidpath failed for pid 100 with errno \(EINVAL)"), "Expected fatal errno message, got \(msg)")
        }
    }

    func testProcessesSkipsUnlinkedCandidateWhoseProcessIsGone() throws {
        // The target's proc_pidpath is "" (runPIDPath maps ENOENT, DarwinProcessEnumerator.swift:254), so
        // it is a candidate and its exec-time path is read. .processGone from that read means it exited
        // between the two calls: not a match, not an error. Until 2026-09-16 this test pinned the opposite
        // — an unlinked target was an "accepted false negative" — which is the orphan of defect 3.
        let targetPath = "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
        let enumerator = DarwinProcessEnumerator(
            pidsRunner: { [100] },
            pidPathRunner: { pid in
                try DarwinProcessEnumerator.runPIDPath(pid: pid) { _, _, _ in
                    errno = ENOENT
                    return 0
                }
            },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in throw ProcessInspectionError.processGone }
        )
        XCTAssertEqual(try enumerator.processes(matchingExecutable: targetPath), [])
    }

    func testRunBSDInfoHandlesESRCHAndThrowsOnEPERMUnexpectedErrnoOrShortRead() throws {
        // ESRCH returns nil
        let esrchInfo = try DarwinProcessEnumerator.runBSDInfo(pid: 123) { _, _, _, _, _ in
            errno = ESRCH
            return 0
        }
        XCTAssertNil(esrchInfo)

        // EPERM throws enumerationFailed
        XCTAssertThrowsError(try DarwinProcessEnumerator.runBSDInfo(pid: 123) { _, _, _, _, _ in
            errno = EPERM
            return -1
        }) { error in
            guard case ProcessInspectionError.enumerationFailed = error else {
                XCTFail("Expected enumerationFailed, got \(error)")
                return
            }
        }

        // Unexpected errno (EINVAL) throws enumerationFailed
        XCTAssertThrowsError(try DarwinProcessEnumerator.runBSDInfo(pid: 123) { _, _, _, _, _ in
            errno = EINVAL
            return -1
        }) { error in
            guard case ProcessInspectionError.enumerationFailed = error else {
                XCTFail("Expected enumerationFailed, got \(error)")
                return
            }
        }

        // Short read throws enumerationFailed
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        XCTAssertThrowsError(try DarwinProcessEnumerator.runBSDInfo(pid: 123) { _, _, _, _, _ in
            return expectedSize - 4
        }) { error in
            guard case ProcessInspectionError.enumerationFailed = error else {
                XCTFail("Expected enumerationFailed, got \(error)")
                return
            }
        }
    }

    // The scan is how the supervisor finds a recorded child at startup and before a reap
    // (AgyChildSupervisor.swift:191, :731). After an agy self-update proc_pidpath reports
    // agy.<ts>.old and then "", so a path-only scan misses the live child and the record is deleted.
    func testProcessesMatchesRenamedBinaryByExecTimePath() throws {
        let launchPath = "/Users/alice/.local/bin/agy"
        let launchArgs = makeProcArgsBuffer(execPath: launchPath, args: [launchPath, "--csrf_token", "abc"])
        let enumerator = DarwinProcessEnumerator(
            pidsRunner: { [100, 200] },
            pidPathRunner: { pid in pid == 100 ? launchPath + ".1789533954304626000.old" : "/bin/other" },
            bsdInfoRunner: { pid in
                guard pid == 100 else { return nil }
                return (sec: 1700000100, usec: 500)
            },
            sysctlArgsRunner: { pid in
                XCTAssertEqual(pid, 100, "only the renamed candidate is asked for its args")
                return launchArgs
            }
        )
        let found = try enumerator.processes(matchingExecutable: launchPath)
        XCTAssertEqual(found.map(\.pid), [100])
        XCTAssertEqual(found.first?.startTimeMicros, 1_700_000_100_000_500)
        XCTAssertEqual(found.first?.executablePath, launchPath, "the handle carries the path it was matched against, so the supervisor's record comparison still holds")
    }

    func testProcessesMatchesUnlinkedBinaryByExecTimePath() throws {
        let launchPath = "/Users/alice/.local/bin/agy"
        let launchArgs = makeProcArgsBuffer(execPath: launchPath, args: [launchPath])
        let enumerator = DarwinProcessEnumerator(
            pidsRunner: { [100] },
            pidPathRunner: { _ in "" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in launchArgs }
        )
        let found = try enumerator.processes(matchingExecutable: launchPath)
        XCTAssertEqual(found.map(\.pid), [100])
        XCTAssertEqual(found.first?.executablePath, launchPath)
    }

    func testProcessesPropagatesArgsInspectionFailureForCandidate() throws {
        // An empty scan deletes the ownership record (AgyChildSupervisor.swift:205-208, :738); a thrown
        // scan keeps it and retries (:189-195). "Could not read this candidate" must therefore throw.
        let launchPath = "/Users/alice/.local/bin/agy"
        let enumerator = DarwinProcessEnumerator(
            pidsRunner: { [100] },
            pidPathRunner: { _ in "" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in throw ProcessInspectionError.enumerationFailed("sysctl size query failed with errno 1") }
        )
        XCTAssertThrowsError(try enumerator.processes(matchingExecutable: launchPath)) { error in
            guard case ProcessInspectionError.enumerationFailed = error else {
                return XCTFail("Expected enumerationFailed, got \(error)")
            }
        }
    }

    func testProcessesSkipsZombieWithoutReadingItsArgs() throws {
        // Pid 300 is a zombie: proc_pidpath answers ESRCH and proc_pidinfo answers nil, and
        // KERN_PROCARGS2 would answer EINVAL — not processGone — and fail the scan. Measured on pid
        // 70803, a defunct child of AdobeAcrobatHelper, 2026-09-17: fourteen consecutive Antigravity
        // reads failed on it. The scan must skip the pid and still return the real match.
        let launchPath = "/Users/alice/.local/bin/agy"
        let argsRead = ThreadSafeFlag()
        let enumerator = DarwinProcessEnumerator(
            pidsRunner: { [300, 200] },
            pidPathRunner: { pid in
                try DarwinProcessEnumerator.runPIDPath(pid: pid) { p, buf, len in
                    if p == 300 {
                        errno = ESRCH
                        return 0
                    }
                    let cStr = launchPath.utf8CString
                    cStr.withUnsafeBufferPointer { ptr in
                        _ = memcpy(buf, ptr.baseAddress!, min(Int(len), ptr.count))
                    }
                    return Int32(cStr.count - 1)
                }
            },
            bsdInfoRunner: { pid in
                guard pid == 200 else { return nil }
                return (sec: 1700000100, usec: 500)
            },
            sysctlArgsRunner: { _ in
                argsRead.setTrue()
                throw ProcessInspectionError.enumerationFailed("sysctl size query failed with errno 22")
            }
        )
        let handles = try enumerator.processes(matchingExecutable: launchPath)
        XCTAssertEqual(handles.map(\.pid), [200])
        XCTAssertFalse(argsRead.value, "the zombie's args were read; the two gone answers must skip it")
    }

    func testProcessesMatchesLivePidWithUnreadablePathByExecTimePath() throws {
        // proc_pidpath ESRCH but proc_pidinfo answers: live, path unreadable (XNU can answer ESRCH
        // for a live process whose text vnode cannot be acquired — Codex, 2026-09-17, not reproduced).
        // One gone answer is not death: the pid is a candidate and the exec-time path decides.
        let launchPath = "/Users/alice/.local/bin/agy"
        let launchArgs = makeProcArgsBuffer(execPath: launchPath, args: [launchPath, "--csrf_token", "abc"])
        let enumerator = DarwinProcessEnumerator(
            pidsRunner: { [100] },
            pidPathRunner: { pid in
                try DarwinProcessEnumerator.runPIDPath(pid: pid) { _, _, _ in
                    errno = ESRCH
                    return 0
                }
            },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in launchArgs }
        )
        XCTAssertEqual(try enumerator.processes(matchingExecutable: launchPath).map(\.pid), [100])
    }

    func testProcessesPropagatesArgsFailureForLivePidWithUnreadablePath() throws {
        // Same live-but-unreadable pid, and its args cannot be read either: that is "could not tell",
        // which must throw so the supervisor keeps the record (AgyChildSupervisor.swift:189-195),
        // never an empty scan, which deletes it (:205-208).
        let launchPath = "/Users/alice/.local/bin/agy"
        let enumerator = DarwinProcessEnumerator(
            pidsRunner: { [100] },
            pidPathRunner: { pid in
                try DarwinProcessEnumerator.runPIDPath(pid: pid) { _, _, _ in
                    errno = ESRCH
                    return 0
                }
            },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in throw ProcessInspectionError.enumerationFailed("sysctl size query failed with errno 22") }
        )
        XCTAssertThrowsError(try enumerator.processes(matchingExecutable: launchPath)) { error in
            guard case ProcessInspectionError.enumerationFailed = error else {
                return XCTFail("Expected enumerationFailed, got \(error)")
            }
        }
    }

    func testProcessesRejectsOldSuffixWhoseExecTimePathIsAnotherProgram() throws {
        let launchPath = "/Users/alice/.local/bin/agy"
        let otherArgs = makeProcArgsBuffer(execPath: "/bin/other_app", args: ["/bin/other_app"])
        let enumerator = DarwinProcessEnumerator(
            pidsRunner: { [100] },
            pidPathRunner: { _ in launchPath + ".1.old" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in otherArgs }
        )
        XCTAssertEqual(try enumerator.processes(matchingExecutable: launchPath), [])
    }

    func testProcessesDoesNotReadArgsForUnrelatedCurrentPaths() throws {
        let launchPath = "/Users/alice/.local/bin/agy"
        let enumerator = DarwinProcessEnumerator(
            pidsRunner: { [100, 200] },
            pidPathRunner: { pid in pid == 100 ? "/bin/other_app" : "/Users/alice/.local/bin/agyx" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { pid in
                XCTFail("pid \(pid) has an unrelated current path and must not be asked for its args")
                throw ProcessInspectionError.enumerationFailed("unexpected args read")
            }
        )
        XCTAssertEqual(try enumerator.processes(matchingExecutable: launchPath), [])
    }

    // MARK: - isAlive Tests

    func testIsAliveReturnsTrueWhenExactPIDStartTimeAndPathMatch() throws {
        let targetPath = "/bin/ls"
        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)

        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in targetPath },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: targetPath)
        XCTAssertTrue(try enumerator.isAlive(handle))
    }

    func testIsAliveSubMicrosecondDifferenceReturnsFalse() throws {
        let targetPath = "/bin/ls"
        let originalDate = Date(timeIntervalSince1970: 1700000100.0005)
        let slightlyDifferentDate = Date(timeIntervalSince1970: 1700000100.0005005)

        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in targetPath },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) }
        )

        let handle = ProcessHandle(pid: 100, startTime: slightlyDifferentDate, startTimeMicros: 1_700_000_100_000_501, executablePath: targetPath)
        XCTAssertFalse(try enumerator.isAlive(handle), "Sub-microsecond difference must return false under exact comparison")

        let exactHandle = ProcessHandle(pid: 100, startTime: originalDate, startTimeMicros: 1_700_000_100_000_500, executablePath: targetPath)
        XCTAssertTrue(try enumerator.isAlive(exactHandle), "Exact timestamp must return true")
    }

    func testIsAliveReturnsFalseWhenStartTimeDiffers() throws {
        let targetPath = "/bin/ls"
        let originalDate = Date(timeIntervalSince1970: 1700000100.0005)

        // Process was recycled and now has a newer start time
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in targetPath },
            bsdInfoRunner: { _ in (sec: 1700000999, usec: 500) }
        )

        let handle = ProcessHandle(pid: 100, startTime: originalDate, startTimeMicros: 1_700_000_100_000_500, executablePath: targetPath)
        XCTAssertFalse(try enumerator.isAlive(handle), "Must return false when start time does not match")
    }

    func testIsAliveReturnsFalseWhenExecutablePathDiffers() throws {
        let targetPath = "/bin/ls"
        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)

        let otherArgs = makeProcArgsBuffer(execPath: "/bin/other_app", args: ["/bin/other_app"])
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/other_app" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in otherArgs }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: targetPath)
        XCTAssertFalse(try enumerator.isAlive(handle), "Must return false when executable path does not match")
    }

    func testIsAliveReturnsFalseWhenPIDIsGone() throws {
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "" },
            bsdInfoRunner: { _ in nil } // Process not found
        )

        let handle = ProcessHandle(pid: 99999, startTime: Date(), startTimeMicros: 1_000_000_000, executablePath: "/bin/ls")
        XCTAssertFalse(try enumerator.isAlive(handle))
    }

    // agy's self-updater renames the running binary to agy.<ts>.old (seen 2026-09-16 14:45:54,
    // child 21348) and later unlinks it. Both leave the child alive with its sockets. Identity
    // must survive both, from the exec-time path, without weakening (pid, startTimeMicros).
    func testIsAliveSurvivesRenameWhenExecTimePathMatches() throws {
        let launchPath = "/Users/alice/.local/bin/agy"
        let launchArgs = makeProcArgsBuffer(execPath: launchPath, args: [launchPath, "--csrf_token", "abc"])
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in launchPath + ".1789533954304626000.old" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in launchArgs }
        )
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1700000100.0005), startTimeMicros: 1_700_000_100_000_500, executablePath: launchPath)
        XCTAssertTrue(try enumerator.isAlive(handle), "A renamed binary is the same process; the exec-time path proves it")
    }

    func testIsAliveSurvivesUnlinkWhenExecTimePathMatches() throws {
        let launchPath = "/Users/alice/.local/bin/agy"
        let launchArgs = makeProcArgsBuffer(execPath: launchPath, args: [launchPath, "--csrf_token", "abc"])
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "" },  // runPIDPath maps ENOENT to "" (DarwinProcessEnumerator.swift:254)
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in launchArgs }
        )
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1700000100.0005), startTimeMicros: 1_700_000_100_000_500, executablePath: launchPath)
        XCTAssertTrue(try enumerator.isAlive(handle), "An unlinked binary is still the same process")
    }

    func testIsAliveReturnsFalseWhenBothPathSourcesNameAnotherProgram() throws {
        let launchPath = "/Users/alice/.local/bin/agy"
        let otherArgs = makeProcArgsBuffer(execPath: "/bin/other_app", args: ["/bin/other_app"])
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in launchPath + ".1.old" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in otherArgs }
        )
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1700000100.0005), startTimeMicros: 1_700_000_100_000_500, executablePath: launchPath)
        XCTAssertFalse(try enumerator.isAlive(handle), "A .old-looking current path is not enough; the exec-time path must equal the record")
    }

    func testIsAliveReturnsFalseWhenPathMismatchesAndArgsReportProcessGone() throws {
        let launchPath = "/Users/alice/.local/bin/agy"
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in throw ProcessInspectionError.processGone }
        )
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1700000100.0005), startTimeMicros: 1_700_000_100_000_500, executablePath: launchPath)
        XCTAssertFalse(try enumerator.isAlive(handle), "Exited between the two reads: not alive, not an error")
    }

    func testIsAliveReturnsFalseWhenPidPathAndPidInfoBothSayGone() throws {
        // proc_pidinfo answered once (start time matched), proc_pidpath then says ESRCH, and the
        // corroborating proc_pidinfo says nil: exited in between. Dead, not an error — KERN_PROCARGS2
        // is not asked, because it answers EINVAL for a gone pid (2026-09-17) and that reads as failure.
        let launchPath = "/Users/alice/.local/bin/agy"
        let infoReads = ThreadSafeCounter()
        let argsRead = ThreadSafeFlag()
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in throw ProcessInspectionError.processGone },
            bsdInfoRunner: { _ in
                infoReads.incrementAndGet() == 1 ? (sec: 1700000100, usec: 500) : nil
            },
            sysctlArgsRunner: { _ in
                argsRead.setTrue()
                throw ProcessInspectionError.enumerationFailed("sysctl size query failed with errno 22")
            }
        )
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1700000100.0005), startTimeMicros: 1_700_000_100_000_500, executablePath: launchPath)
        XCTAssertFalse(try enumerator.isAlive(handle))
        XCTAssertFalse(argsRead.value, "args must not be read for a pid both reads call gone")
    }

    func testIsAliveSurvivesUnreadablePathWhenExecTimePathMatches() throws {
        // proc_pidpath ESRCH, proc_pidinfo still answers: live with an unreadable path. The exec-time
        // path proves it is our child, exactly as after an unlink.
        let launchPath = "/Users/alice/.local/bin/agy"
        let launchArgs = makeProcArgsBuffer(execPath: launchPath, args: [launchPath, "--csrf_token", "abc"])
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in throw ProcessInspectionError.processGone },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in launchArgs }
        )
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1700000100.0005), startTimeMicros: 1_700_000_100_000_500, executablePath: launchPath)
        XCTAssertTrue(try enumerator.isAlive(handle))
    }

    func testIsAlivePropagatesArgsFailureWhenPathUnreadableOnLivePid() throws {
        // Live, path unreadable, args unreadable too: "could not tell", which throws — never false,
        // which would make the supervisor spawn a second child beside a live one (defect 3's shape).
        let launchPath = "/Users/alice/.local/bin/agy"
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in throw ProcessInspectionError.processGone },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in throw ProcessInspectionError.enumerationFailed("sysctl size query failed with errno 22") }
        )
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1700000100.0005), startTimeMicros: 1_700_000_100_000_500, executablePath: launchPath)
        XCTAssertThrowsError(try enumerator.isAlive(handle)) { error in
            guard case ProcessInspectionError.enumerationFailed = error else {
                return XCTFail("Expected enumerationFailed, got \(error)")
            }
        }
    }

    func testIsAlivePropagatesArgsInspectionFailureInsteadOfReportingDeath() throws {
        let launchPath = "/Users/alice/.local/bin/agy"
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in throw ProcessInspectionError.enumerationFailed("sysctl size query failed with errno 1") }
        )
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1700000100.0005), startTimeMicros: 1_700_000_100_000_500, executablePath: launchPath)
        XCTAssertThrowsError(try enumerator.isAlive(handle), "could not tell is not the same answer as dead") { error in
            guard case ProcessInspectionError.enumerationFailed = error else {
                return XCTFail("Expected enumerationFailed, got \(error)")
            }
        }
    }

    func testIsAliveDoesNotReadArgsWhenCurrentPathAlreadyMatches() throws {
        let launchPath = "/Users/alice/.local/bin/agy"
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in launchPath },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in
                XCTFail("KERN_PROCARGS2 must not be read when proc_pidpath already matches")
                throw ProcessInspectionError.enumerationFailed("unexpected args read")
            }
        )
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1700000100.0005), startTimeMicros: 1_700_000_100_000_500, executablePath: launchPath)
        XCTAssertTrue(try enumerator.isAlive(handle))
    }

    func testIsAliveStillRejectsStartTimeMismatchEvenWhenExecTimePathMatches() throws {
        let launchPath = "/Users/alice/.local/bin/agy"
        let launchArgs = makeProcArgsBuffer(execPath: launchPath, args: [launchPath])
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in launchPath + ".1.old" },
            bsdInfoRunner: { _ in (sec: 1700000999, usec: 500) },
            sysctlArgsRunner: { _ in launchArgs }
        )
        let handle = ProcessHandle(pid: 100, startTime: Date(timeIntervalSince1970: 1700000100.0005), startTimeMicros: 1_700_000_100_000_500, executablePath: launchPath)
        XCTAssertFalse(try enumerator.isAlive(handle), "A recycled pid with the right path is still a different process")
    }

    // MARK: - Exec-time path

    func testParseExecutablePathReturnsExecPathNotArgvZero() throws {
        // argv[0] is deliberately the bare name so the assertion cannot be satisfied by reading argv
        let data = makeProcArgsBuffer(
            execPath: "/Users/alice/.local/bin/agy",
            args: ["agy", "--csrf_token", "abc"]
        )
        XCTAssertEqual(try DarwinProcessEnumerator.parseExecutablePath(from: data), "/Users/alice/.local/bin/agy")
    }

    func testParseExecutablePathRejectsMissingTerminator() {
        var data = Data()
        var argc = Int32(1).littleEndian
        data.append(Data(bytes: &argc, count: MemoryLayout<Int32>.size))
        data.append(Data("/Users/alice/.local/bin/agy".utf8))  // no NUL
        XCTAssertThrowsError(try DarwinProcessEnumerator.parseExecutablePath(from: data)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .malformedArguments)
        }
    }

    func testParseExecutablePathRejectsBufferShorterThanHeader() {
        let data = Data([0x01, 0x00])
        XCTAssertThrowsError(try DarwinProcessEnumerator.parseExecutablePath(from: data)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .malformedArguments)
        }
    }

    func testParseExecutablePathRejectsEmptyPath() {
        // argc = 1, then an immediate NUL where the path should be
        var data = Data()
        var argc = Int32(1).littleEndian
        data.append(Data(bytes: &argc, count: MemoryLayout<Int32>.size))
        data.append(0)
        XCTAssertThrowsError(try DarwinProcessEnumerator.parseExecutablePath(from: data)) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .malformedArguments)
        }
    }

    // MARK: - Live Current Process Integration Test

    func testCurrentProcessIdentityIntegration() throws {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let enumerator = DarwinProcessEnumerator()

        // Test real libproc path resolution for current process
        let handleOpt = try enumerator.currentProcessHandle()
        XCTAssertNotNil(handleOpt)
        guard let handle = handleOpt else { return }

        XCTAssertEqual(handle.pid, currentPID)
        XCTAssertFalse(handle.executablePath.isEmpty)
        XCTAssertTrue(try enumerator.isAlive(handle))

        // Stale handle with modified start time must report not alive
        let staleHandle = ProcessHandle(
            pid: handle.pid,
            startTime: handle.startTime.addingTimeInterval(-1000),
            startTimeMicros: handle.startTimeMicros - 1_000_000_000,
            executablePath: handle.executablePath
        )
        XCTAssertFalse(try enumerator.isAlive(staleHandle))

        // Finding current process via processes(matchingExecutable:)
        let matching = try enumerator.processes(matchingExecutable: handle.executablePath)
        XCTAssertTrue(matching.contains(where: { $0.pid == currentPID }))
    }

    // MARK: - Secret Containment & Leak Prevention

    func testSentinelSecretNeverAppearsInThrownErrors() throws {
        let sentinelToken = "SUPER_SECRET_TOKEN_LEAK_CHECK_XYZ_12345"
        let buffer = makeProcArgsBuffer(
            execPath: "/bin/language_server",
            args: ["language_server", "--csrf_token", sentinelToken, "--csrf_token", "duplicate"]
        )

        let targetDate = Date(timeIntervalSince1970: 1700000100.0005)
        let enumerator = DarwinProcessEnumerator(
            pidPathRunner: { _ in "/bin/language_server" },
            bsdInfoRunner: { _ in (sec: 1700000100, usec: 500) },
            sysctlArgsRunner: { _ in buffer }
        )

        let handle = ProcessHandle(pid: 100, startTime: targetDate, startTimeMicros: 1_700_000_100_000_500, executablePath: "/bin/language_server")
        do {
            _ = try enumerator.secretFlag(.csrfToken, for: handle)
            XCTFail("Expected duplicateFlag error")
        } catch {
            let errorString = String(describing: error)
            let localizedString = error.localizedDescription
            XCTAssertFalse(errorString.contains(sentinelToken), "Error description must not contain secret")
            XCTAssertFalse(localizedString.contains(sentinelToken), "Localized description must not contain secret")
        }
    }

    // MARK: - Task 3b: Errno Discipline Tests

    func testRunPIDPathClearsStaleErrnoBeforeTheCall() throws {
        let entryErrno = ThreadSafeCounter()
        errno = ESRCH
        XCTAssertThrowsError(try DarwinProcessEnumerator.runPIDPath(pid: 4242) { _, _, _ in
            if errno == 0 {
                _ = entryErrno.incrementAndGet()
            }
            errno = EPERM
            return 0
        })
        XCTAssertEqual(entryErrno.incrementAndGet(), 2, "production must clear errno immediately before the call (entry was 0)")
    }

    func testRunBSDInfoClearsStaleErrnoBeforeTheCall() throws {
        let entryErrno = ThreadSafeCounter()
        errno = ESRCH
        XCTAssertThrowsError(try DarwinProcessEnumerator.runBSDInfo(pid: 4242) { _, _, _, _, _ in
            if errno == 0 {
                _ = entryErrno.incrementAndGet()
            }
            errno = EPERM
            return 0
        })
        XCTAssertEqual(entryErrno.incrementAndGet(), 2, "production must clear errno immediately before the call (entry was 0)")
    }

    func testRunPIDPathPositiveReturnIgnoresStaleErrno() throws {
        let path = try DarwinProcessEnumerator.runPIDPath(pid: 4242) { _, buf, _ in
            buf?.pointee = 0
            errno = EPERM
            return 1
        }
        XCTAssertEqual(path, "")
    }

    func testRunBSDInfoPositiveReturnIgnoresStaleErrno() throws {
        let info = try DarwinProcessEnumerator.runBSDInfo(pid: 4242) { _, _, _, buf, size in
            guard let buf else { return 0 }
            var bsd = proc_bsdinfo()
            bsd.pbi_start_tvsec = 1700000000
            bsd.pbi_start_tvusec = 500
            withUnsafeBytes(of: &bsd) { src in
                buf.copyMemory(from: src.baseAddress!, byteCount: min(Int(size), src.count))
            }
            errno = EPERM
            return size
        }
        XCTAssertNotNil(info)
        XCTAssertEqual(info?.sec, 1700000000)
    }

    func testRunSysctlArgsSizeQueryClearsStaleErrnoAndHandlesESRCH() throws {
        let sizeEntryErrno = ThreadSafeCounter()
        errno = EPERM
        XCTAssertThrowsError(try DarwinProcessEnumerator.runSysctlArgs(pid: 4242) { _, _, _, _ in
            if errno == 0 {
                _ = sizeEntryErrno.incrementAndGet()
            }
            errno = ESRCH
            return -1
        }) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .processGone)
        }
        XCTAssertEqual(sizeEntryErrno.incrementAndGet(), 2, "sysctl size query must clear errno before call")
    }

    func testRunSysctlArgsPopulationClearsStaleErrnoAndHandlesESRCH() throws {
        let sizeEntryErrno = ThreadSafeCounter()
        let popEntryErrno = ThreadSafeCounter()
        errno = EPERM
        XCTAssertThrowsError(try DarwinProcessEnumerator.runSysctlArgs(pid: 4242) { _, _, buf, size in
            if buf == nil {
                if errno == 0 {
                    _ = sizeEntryErrno.incrementAndGet()
                }
                size?.pointee = 64
                return 0
            } else {
                if errno == 0 {
                    _ = popEntryErrno.incrementAndGet()
                }
                errno = ESRCH
                return -1
            }
        }) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .processGone)
        }
        XCTAssertEqual(sizeEntryErrno.incrementAndGet(), 2, "sysctl size query must clear errno before call")
        XCTAssertEqual(popEntryErrno.incrementAndGet(), 2, "sysctl population must clear errno before call")
    }

    func testRunSysctlArgsSizeQueryFailureWithoutErrnoThrowsEnumerationFailed() throws {
        XCTAssertThrowsError(try DarwinProcessEnumerator.runSysctlArgs(pid: 4242) { _, _, _, _ in
            return -1
        }) { error in
            guard case .enumerationFailed(let msg) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(msg.contains("sysctl size query failed"))
        }
    }

    func testRunSysctlArgsPopulationFailureWithoutErrnoThrowsEnumerationFailed() throws {
        XCTAssertThrowsError(try DarwinProcessEnumerator.runSysctlArgs(pid: 4242) { _, _, buf, size in
            if buf == nil {
                size?.pointee = 64
                return 0
            } else {
                return -1
            }
        }) { error in
            guard case .enumerationFailed(let msg) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(msg.contains("sysctl data read failed"))
        }
    }

    func testRunSysctlArgsSizeZeroThrowsProcessGone() throws {
        XCTAssertThrowsError(try DarwinProcessEnumerator.runSysctlArgs(pid: 4242) { _, _, _, size in
            size?.pointee = 0
            return 0
        }) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .processGone)
        }
    }

    func testRunSysctlArgsPositiveReturnSucceeds() throws {
        let expectedBytes: [UInt8] = [1, 2, 3, 4, 5]
        let data = try DarwinProcessEnumerator.runSysctlArgs(pid: 4242) { _, _, buf, size in
            if let buf {
                buf.copyMemory(from: expectedBytes, byteCount: expectedBytes.count)
                size?.pointee = expectedBytes.count
                return 0
            } else {
                size?.pointee = expectedBytes.count
                return 0
            }
        }
        XCTAssertEqual(Array(data), expectedBytes)
    }
}
