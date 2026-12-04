import XCTest
import Foundation
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class AgyProcessLauncherTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-launcher-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o755
        ])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    func testAgyLaunchRequestCanonicalisesInputURL() {
        let symlinkDir = tempDir.appendingPathComponent("symlink-dir")
        try? FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: tempDir)
        let uncanonicalURL = symlinkDir.appendingPathComponent("agy")
        let request = AgyLaunchRequest(executable: uncanonicalURL)
        XCTAssertEqual(request.executable.path, uncanonicalURL.resolvingSymlinksInPath().path)
    }

    // The tests below verify the launcher's post-run continuation and failure diagnostics.
    // The executable is always a temporary shell script in this test's own directory, never the
    // installed `agy`: the billable-session invariant forbids the suite spawning a real agent.
    // When post-launch identity establishment fails, the launcher deliberately sends no signal
    // (Decision 1 & Finding 1: signalling unverified PIDs risks hitting recycled processes)
    // and reports that cleanup was not attempted because identity could not be established.

    /// Creates an executable temp file with the given contents and returns its URL.
    private func makeExecutable(named name: String, contents: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// Returns the live processes running `executablePath`, and **throws** when the process table
    /// cannot be inspected.
    private func liveChildren(of executablePath: String) throws -> [ProcessHandle] {
        try DarwinProcessEnumerator().processes(matchingExecutable: executablePath)
    }

    /// Bounded polling helper backed by the real DarwinProcessEnumerator that waits for children
    /// to exit following PTY master closure (EOF propagation), throwing if inspection fails.
    private func waitForChildrenToExit(of executablePath: String, timeout: TimeInterval = 1.0) throws -> [ProcessHandle] {
        let enumerator = DarwinProcessEnumerator()
        let deadline = ContinuousClock.now + .seconds(timeout)
        while ContinuousClock.now < deadline {
            let matches = try enumerator.processes(matchingExecutable: executablePath)
            if matches.isEmpty {
                return []
            }
            usleep(5_000)
        }
        return try enumerator.processes(matchingExecutable: executablePath)
    }

    func testPostLaunchInspectionFailureIsDistinctAndReportsUnsignalledChild() throws {
        let binaryURL = try makeExecutable(named: "agy", contents: "#!/bin/sh\nread line\n")
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])

        struct InspectionBroken: Error {}
        final class ThrowingEnum: ProcessEnumerator, @unchecked Sendable {
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { throw InspectionBroken() }
            func isAlive(_ process: ProcessHandle) throws -> Bool { throw InspectionBroken() }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let launcher = AgyProcessLauncher()
        XCTAssertThrowsError(
            try launcher.launch(
                request: AgyLaunchRequest(executable: binaryURL),
                resolver: resolver,
                processEnumerator: ThrowingEnum()
            )
        ) { error in
            guard case ReadFailure.transport(let msg)? = error as? ReadFailure else {
                return XCTFail("Inspection failure must be .transport, not a spawn failure: \(error)")
            }
            XCTAssertTrue(
                msg.contains("process inspection failed"),
                "this cause must stay distinguishable from openpty, exec and PID-not-found: \(msg)"
            )
            XCTAssertTrue(
                msg.contains("no signal was sent because identity could not be established"),
                "diagnostic must report that no signal was sent: \(msg)"
            )
            XCTAssertTrue(
                msg.contains("closure of owned PTY master was attempted"),
                "diagnostic must report that closure of owned PTY master was attempted: \(msg)"
            )
            XCTAssertTrue(
                msg.contains("final state is unknown"),
                "diagnostic must report that final state is unknown: \(msg)"
            )
        }

        // The child script (`read line`) exits cleanly because launch() closed masterFD, propagating EOF.
        let survivors = try waitForChildrenToExit(of: binaryURL.path)
        XCTAssertEqual(
            survivors.count, 0,
            "child should exit naturally upon EOF when masterFD is closed, got survivors: \(survivors)"
        )
    }

    func testLaunchedPIDNotFoundIsDistinctAndReportsUnsignalledChild() throws {
        let binaryURL = try makeExecutable(named: "agy", contents: "#!/bin/sh\nread line\n")
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])

        final class EmptyEnum: ProcessEnumerator, @unchecked Sendable {
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [] }
            func isAlive(_ process: ProcessHandle) throws -> Bool { false }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let launcher = AgyProcessLauncher()
        XCTAssertThrowsError(
            try launcher.launch(
                request: AgyLaunchRequest(executable: binaryURL),
                resolver: resolver,
                processEnumerator: EmptyEnum()
            )
        ) { error in
            guard case ReadFailure.unavailable(.providerSpawnFailed(let msg))? = error as? ReadFailure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(error)")
            }
            XCTAssertTrue(
                msg.contains("not found"),
                "PID-not-found must stay distinguishable from the other spawn causes: \(msg)"
            )
            XCTAssertTrue(
                msg.contains("no signal was sent because identity could not be established"),
                "diagnostic must report that no signal was sent: \(msg)"
            )
            XCTAssertTrue(
                msg.contains("closure of owned PTY master was attempted"),
                "diagnostic must report that closure of owned PTY master was attempted: \(msg)"
            )
            XCTAssertTrue(
                msg.contains("final state is unknown"),
                "diagnostic must report that final state is unknown: \(msg)"
            )
        }

        let survivors = try waitForChildrenToExit(of: binaryURL.path)
        XCTAssertEqual(
            survivors.count, 0,
            "child should exit upon EOF when masterFD is closed, got survivors: \(survivors)"
        )
    }

    /// Verifies that when a child's identity cannot be established, recordUnusableChildState
    /// sends no signal to the process and reports the three facts separately.
    func testRecordUnusableChildStateSendsNoSignalAndReportsUnsignalledChild() throws {
        let trapLog = tempDir.appendingPathComponent("trap.log")
        let pipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap 'echo got_term >> \"$1\"' TERM; cat", "--", trapLog.path]
        process.standardInput = pipe
        try process.run()

        let deadline = ContinuousClock.now + .seconds(1.0)
        while !process.isRunning && ContinuousClock.now < deadline {
            usleep(5_000)
        }
        XCTAssertTrue(process.isRunning, "precondition: child must be running")

        let leak = AgyProcessLauncher.recordUnusableChildState(process)
        let message = try XCTUnwrap(
            leak,
            "running child must be reported when cleanup is not attempted"
        )
        XCTAssertTrue(
            message.contains("no signal was sent because identity could not be established"),
            "diagnostic must report no signal was sent: \(message)"
        )
        XCTAssertTrue(
            message.contains("closure of owned PTY master was attempted"),
            "diagnostic must report closure of owned PTY master was attempted: \(message)"
        )
        XCTAssertTrue(
            message.contains("final state is unknown"),
            "diagnostic must report final state is unknown: \(message)"
        )
        XCTAssertTrue(
            process.isRunning,
            "process must NOT be terminated by recordUnusableChildState"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: trapLog.path),
            "no SIGTERM must be delivered to the child"
        )

        // Clean up safely by closing standardInput pipe, giving child EOF so it exits naturally
        try pipe.fileHandleForWriting.close()
        process.waitUntilExit()
        XCTAssertFalse(process.isRunning, "child exits naturally on EOF")
        XCTAssertEqual(process.terminationReason, .exit, "process must have exited normally upon EOF, not from an uncaught signal")
        XCTAssertEqual(process.terminationStatus, 0, "process must exit with status 0 on clean EOF")
    }

    /// If the process has already exited by the time recordUnusableChildState is called,
    /// it waits for Foundation task cleanup and reports nothing (returns nil).
    /// Does not pre-run waitUntilExit in the test, verifying recordUnusableChildState operates on exited state.
    func testRecordUnusableChildStateReturnsNilWhenProcessAlreadyExited() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/echo")
        process.arguments = ["ok"]
        try process.run()

        // Wait monotonically until Foundation observes the process has stopped running,
        // without pre-calling waitUntilExit() in the test.
        let deadline = ContinuousClock.now + .seconds(1.0)
        while process.isRunning && ContinuousClock.now < deadline {
            usleep(1_000)
        }
        XCTAssertFalse(process.isRunning, "precondition: child must have exited before helper call")

        let leak = AgyProcessLauncher.recordUnusableChildState(process)
        XCTAssertNil(leak, "already exited child should report no leak")
        XCTAssertEqual(process.terminationStatus, 0, "termination status must be 0")
    }

    /// P1-a: Proves that AgyLaunchedChild is the sole close authority and that deinit does not
    /// double-close the master descriptor or close an unrelated descriptor reallocated into that slot.
    func testLaunchedChildDeinitDoesNotDoubleCloseOrCloseRecycledDescriptor() throws {
        var masterFD: Int32 = 0
        var slaveFD: Int32 = 0
        guard openpty(&masterFD, &slaveFD, nil, nil, nil) == 0 else {
            throw XCTSkip("openpty failed")
        }
        close(slaveFD)

        let handle = ProcessHandle(pid: 1234, startTime: Date(), startTimeMicros: 1000, executablePath: "/bin/sh")
        var child: AgyLaunchedChild? = AgyLaunchedChild(handle: handle, masterFD: masterFD)

        // Explicitly close through the primary close authority (e.g. drain or supervisor cleanup)
        child?.closeMaster()

        // Allocate a replacement descriptor into the freed slot. POSIX open() allocates lowest available int.
        let replacementFD = open("/dev/null", O_RDONLY)
        guard replacementFD >= 0 else {
            return XCTFail("Failed to allocate replacement descriptor")
        }
        defer { close(replacementFD) }
        XCTAssertEqual(replacementFD, masterFD, "replacement descriptor must occupy the freed descriptor slot")

        // Release the child so deinit runs
        child = nil

        // Verify the replacement descriptor was NOT closed by child.deinit
        var statBuf = stat()
        let fstatResult = fstat(replacementFD, &statBuf)
        XCTAssertEqual(fstatResult, 0, "replacement descriptor must remain open; child deinit must not double-close (errno: \(errno))")
    }

    func testOpenptyFailureIsDistinctAndThrowsSpawnFailed() throws {
        let binaryURL = try makeExecutable(named: "agy", contents: "#!/bin/sh\necho ok\n")
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = AgyProcessLauncher(
            ptyOpener: { _, _ in -1 },
            errnoProvider: { EMFILE }
        )

        XCTAssertThrowsError(
            try launcher.launch(
                request: AgyLaunchRequest(executable: binaryURL),
                resolver: resolver,
                processEnumerator: DarwinProcessEnumerator()
            )
        ) { error in
            guard case ReadFailure.unavailable(.providerSpawnFailed(let msg))? = error as? ReadFailure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(error)")
            }
            XCTAssertTrue(
                msg.contains("openpty failed with errno \(EMFILE)"),
                "openpty failure must name the errno and stay distinct: \(msg)"
            )
        }
    }

    func testExecFailureIsDistinctFromEveryOtherSpawnCause() throws {
        // Executable bit set, but not a valid program and no shebang, so exec fails with ENOEXEC.
        let binaryURL = try makeExecutable(named: "agy", contents: "\u{0}not a program\n")
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])

        let launcher = AgyProcessLauncher()
        XCTAssertThrowsError(
            try launcher.launch(
                request: AgyLaunchRequest(executable: binaryURL),
                resolver: resolver,
                processEnumerator: DarwinProcessEnumerator()
            )
        ) { error in
            guard case ReadFailure.unavailable(.providerSpawnFailed(let msg))? = error as? ReadFailure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(error)")
            }
            XCTAssertTrue(
                msg.contains("process execution failed"),
                "an exec failure must not collapse into the openpty or PID-not-found wording: \(msg)"
            )
        }
    }

    func testRejectsNonEmptyArguments() throws {
        let binaryURL = tempDir.appendingPathComponent("agy")
        let script = "#!/bin/sh\necho ok\n"
        try script.write(to: binaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = AgyProcessLauncher()
        let request = AgyLaunchRequest(executable: binaryURL, arguments: ["--help"])
        let procEnum = DarwinProcessEnumerator()

        XCTAssertThrowsError(try launcher.launch(request: request, resolver: resolver, processEnumerator: procEnum)) { error in
            let expectedFailure = ReadFailure.unavailable(.providerSpawnFailed("Antigravity spawn failed: non-empty arguments rejected"))
            XCTAssertEqual(error as? ReadFailure, expectedFailure)
            // Verify scheduling effect: local policy rejection must receive normal cadence, NOT exponential retry backoff
            if let failure = error as? ReadFailure {
                XCTAssertEqual(FailurePolicy.effect(for: failure), .normalCadence)
            }
        }
    }

    func testRejectsExecutableDifferingFromResolverOutput() throws {
        let binaryURL = tempDir.appendingPathComponent("agy")
        let script = "#!/bin/sh\necho ok\n"
        try script.write(to: binaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let otherBinaryURL = tempDir.appendingPathComponent("other-agy")
        try script.write(to: otherBinaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = AgyProcessLauncher()
        let request = AgyLaunchRequest(executable: otherBinaryURL, arguments: [])
        let procEnum = DarwinProcessEnumerator()

        XCTAssertThrowsError(try launcher.launch(request: request, resolver: resolver, processEnumerator: procEnum)) { error in
            let expectedFailure = ReadFailure.unavailable(.providerSpawnFailed("Antigravity spawn failed: executable path mismatch with resolver"))
            XCTAssertEqual(error as? ReadFailure, expectedFailure)
            // Verify scheduling effect: configuration mismatch must receive normal cadence, NOT exponential retry backoff
            if let failure = error as? ReadFailure {
                XCTAssertEqual(FailurePolicy.effect(for: failure), .normalCadence)
            }
        }
    }

    /// N1: Proves that drain() cannot read from a descriptor once closeMaster() has been called on it,
    /// preventing silent consumption of data from a recycled file descriptor.
    func testDrainDoesNotReadRecycledDescriptorAfterClose() throws {
        var masterFD: Int32 = 0
        var slaveFD: Int32 = 0
        guard openpty(&masterFD, &slaveFD, nil, nil, nil) == 0 else {
            throw XCTSkip("openpty failed")
        }
        close(slaveFD)

        let flags = fcntl(masterFD, F_GETFL, 0)
        XCTAssertGreaterThanOrEqual(flags, 0)
        XCTAssertGreaterThanOrEqual(fcntl(masterFD, F_SETFL, flags | O_NONBLOCK), 0)

        let handle = ProcessHandle(pid: 5432, startTime: Date(), startTimeMicros: 1000, executablePath: "/bin/sh")
        let child = AgyLaunchedChild(handle: handle, masterFD: masterFD)

        // Close through the owner
        child.closeMaster()

        // Allocate a replacement descriptor into the freed slot.
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else {
            return XCTFail("pipe allocation failed")
        }
        defer {
            close(pipeFDs[0])
            close(pipeFDs[1])
        }

        XCTAssertEqual(pipeFDs[0], masterFD, "replacement read descriptor must occupy the freed descriptor slot")

        // Write sentinel data into the replacement pipe
        let sentinel = "SENTINEL_DATA"
        sentinel.withCString { ptr in
            _ = Darwin.write(pipeFDs[1], ptr, strlen(ptr))
        }

        // Invoke drain on the closed child
        child.drain()

        // Verify the sentinel data was NOT consumed by child.drain()
        var readBuf = [UInt8](repeating: 0, count: 64)
        let bytesRead = Darwin.read(pipeFDs[0], &readBuf, readBuf.count)
        XCTAssertEqual(bytesRead, sentinel.utf8.count, "sentinel data must remain unconsumed in replacement pipe")
        let received = String(decoding: readBuf.prefix(bytesRead), as: UTF8.self)
        XCTAssertEqual(received, sentinel, "sentinel data must match exactly")
    }

    /// Proves that when drain() encounters a terminal condition (such as EOF) with cancellation already
    /// pending on the Task, the recorded terminal cause wins over cancellation.
    /// Gate finding, round 8: the post-loop cancellation check previously returned a hardcoded `.cancelled`,
    /// overwriting the terminal cause recorded in the loop whenever cancellation arrived while reading.
    func testDrainTerminalResultPreservedWhenCancellationIsPending() async throws {
        var masterFD: Int32 = 0
        var slaveFD: Int32 = 0
        guard openpty(&masterFD, &slaveFD, nil, nil, nil) == 0 else {
            throw XCTSkip("openpty failed")
        }
        defer {
            close(slaveFD)
            close(masterFD)
        }

        let handle = ProcessHandle(pid: 7788, startTime: Date(), startTimeMicros: 1000, executablePath: "/bin/sh")
        let readEntered = DispatchSemaphore(value: 0)
        let cancellationRequested = DispatchSemaphore(value: 0)

        // Report EOF, but only after the test has had the chance to cancel the task. That orders the
        // race deterministically: the loop breaks with `.eof`, and cancellation is already pending
        // when the post-loop check runs.
        let child = AgyLaunchedChild(
            handle: handle,
            masterFD: masterFD,
            readFn: { _, _, _ in
                readEntered.signal()
                _ = cancellationRequested.wait(timeout: .now() + .seconds(2))
                return 0
            }
        )

        let task = Task.detached { child.drain() }
        XCTAssertEqual(readEntered.wait(timeout: .now() + .seconds(2)), .success)
        task.cancel()
        cancellationRequested.signal()

        let result = await task.value
        XCTAssertEqual(
            result.termination,
            .eof,
            "cancellation arriving after the loop broke must not overwrite the cause the loop recorded"
        )
    }

    /// N1: Proves that drain() holds lock across read(), preventing concurrent closeMaster()
    /// from interleaving between the isClosed check and read(), closing the descriptor, and
    /// allowing drain() to read from a recycled file descriptor.
    func testDrainHoldsLockAcrossReadPreventingRecycledReadRace() throws {
        var masterFD: Int32 = 0
        var slaveFD: Int32 = 0
        guard openpty(&masterFD, &slaveFD, nil, nil, nil) == 0 else {
            throw XCTSkip("openpty failed")
        }
        close(slaveFD)

        let flags = fcntl(masterFD, F_GETFL, 0)
        XCTAssertGreaterThanOrEqual(flags, 0)
        XCTAssertGreaterThanOrEqual(fcntl(masterFD, F_SETFL, flags | O_NONBLOCK), 0)

        let handle = ProcessHandle(pid: 5432, startTime: Date(), startTimeMicros: 1000, executablePath: "/bin/sh")

        let drainEnteredRead = DispatchSemaphore(value: 0)
        let closeAttemptStarted = DispatchSemaphore(value: 0)
        let closeMasterReturned = DispatchSemaphore(value: 0)
        let drainFinished = DispatchSemaphore(value: 0)
        let closeInterleavedWithRead = ObservedInt32Box()
        let bytesRead = ObservedInt32Box()

        let child = AgyLaunchedChild(
            handle: handle,
            masterFD: masterFD,
            readFn: { fd, buf, count in
                drainEnteredRead.signal()
                // Wait for the closer to start its attempt before starting our wait on closeMasterReturned.
                // This eliminates scheduling latency between drainEnteredRead and the closer invoking closeMaster().
                _ = closeAttemptStarted.wait(timeout: .now() + .seconds(5))
                // If lock is NOT held across readFn (the N1 bug), child.closeMaster() on the closing
                // thread acquires lock immediately, closes the descriptor, and signals closeMasterReturned.
                // We wait up to 2 seconds for that signal.
                // In the correct implementation, closeMaster() is blocked on lock until readFn finishes,
                // so this wait times out (provided the closing thread is scheduled within the 2-second timeout window)
                // and closeInterleavedWithRead remains -1. Under the N1 defect, closeMaster() acquires lock and
                // signals closeMasterReturned within milliseconds.
                if closeMasterReturned.wait(timeout: .now() + .seconds(2)) == .success {
                    closeInterleavedWithRead.value = 1
                }
                let res = Darwin.read(fd, buf, count)
                bytesRead.value = Int32(res)
                return res
            }
        )

        DispatchQueue.global().async {
            child.drain()
            drainFinished.signal()
        }

        // Wait until drain has entered readFn
        XCTAssertEqual(drainEnteredRead.wait(timeout: .now() + .seconds(1)), .success)

        // Signal that close attempt is starting immediately before invoking closeMaster()
        closeAttemptStarted.signal()

        // Attempt to closeMaster() and recycle descriptor while drain is inside readFn.
        // If drain holds the lock across readFn, closeMaster() MUST block until readFn finishes.
        child.closeMaster()

        // Allocate replacement pipe into freed slot if closed
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else {
            return XCTFail("pipe allocation failed")
        }
        defer {
            close(pipeFDs[0])
            close(pipeFDs[1])
        }

        let sentinel = "RECYCLED_DATA"
        sentinel.withCString { ptr in
            _ = Darwin.write(pipeFDs[1], ptr, strlen(ptr))
        }

        // Signal only AFTER closeMaster() and replacement pipe setup has returned
        closeMasterReturned.signal()

        XCTAssertEqual(drainFinished.wait(timeout: .now() + .seconds(4)), .success)

        XCTAssertEqual(
            closeInterleavedWithRead.value,
            -1,
            "closeMaster() must not execute while read() is in progress under lock"
        )
        XCTAssertNotEqual(
            bytesRead.value,
            Int32(sentinel.utf8.count),
            "drain() must not read sentinel data from recycled descriptor"
        )
    }

    /// N2: Proves that fcntl F_GETFL failure throws a distinct spawn-failure diagnostic naming the errno
    /// and immediately closes both master and slave descriptors without leaking them.
    func testFcntlGetflFailureIsDistinctClosesDescriptorsAndThrowsSpawnFailed() throws {
        let binaryURL = try makeExecutable(named: "agy", contents: "#!/bin/sh\necho ok\n")
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])

        let fdBox = FDBox()

        let launcher = AgyProcessLauncher(
            ptyOpener: { master, slave in
                let res = openpty(master, slave, nil, nil, nil)
                fdBox.record(master: master.pointee, slave: slave.pointee)
                return res
            },
            errnoProvider: { EBADF },
            fcntlFn: { fd, cmd, arg in
                if cmd == F_GETFL {
                    return -1
                }
                return fcntl(fd, cmd, arg)
            }
        )

        XCTAssertThrowsError(
            try launcher.launch(
                request: AgyLaunchRequest(executable: binaryURL),
                resolver: resolver,
                processEnumerator: DarwinProcessEnumerator()
            )
        ) { error in
            guard case ReadFailure.unavailable(.providerSpawnFailed(let msg))? = error as? ReadFailure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(error)")
            }
            XCTAssertTrue(
                msg.contains("fcntl F_GETFL failed with errno \(EBADF)"),
                "fcntl F_GETFL failure must name the errno and stay distinct: \(msg)"
            )
        }

        // Verify that neither master nor slave descriptor was leaked
        var statBuf = stat()
        XCTAssertNotEqual(fstat(fdBox.masterFD, &statBuf), 0, "masterFD must be closed on fcntl failure")
        XCTAssertNotEqual(fstat(fdBox.slaveFD, &statBuf), 0, "slaveFD must be closed on fcntl failure")
    }

    /// N2: Proves that fcntl F_SETFL failure throws a distinct spawn-failure diagnostic naming the errno
    /// and immediately closes both master and slave descriptors without leaking them.
    func testFcntlSetflFailureIsDistinctClosesDescriptorsAndThrowsSpawnFailed() throws {
        let binaryURL = try makeExecutable(named: "agy", contents: "#!/bin/sh\necho ok\n")
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])

        let fdBox = FDBox()

        let launcher = AgyProcessLauncher(
            ptyOpener: { master, slave in
                let res = openpty(master, slave, nil, nil, nil)
                fdBox.record(master: master.pointee, slave: slave.pointee)
                return res
            },
            errnoProvider: { EINVAL },
            fcntlFn: { fd, cmd, arg in
                if cmd == F_SETFL {
                    return -1
                }
                return fcntl(fd, cmd, arg)
            }
        )

        XCTAssertThrowsError(
            try launcher.launch(
                request: AgyLaunchRequest(executable: binaryURL),
                resolver: resolver,
                processEnumerator: DarwinProcessEnumerator()
            )
        ) { error in
            guard case ReadFailure.unavailable(.providerSpawnFailed(let msg))? = error as? ReadFailure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(error)")
            }
            XCTAssertTrue(
                msg.contains("fcntl F_SETFL failed with errno \(EINVAL)"),
                "fcntl F_SETFL failure must name the errno and stay distinct: \(msg)"
            )
        }

        // Verify that neither master nor slave descriptor was leaked
        var statBuf = stat()
        XCTAssertNotEqual(fstat(fdBox.masterFD, &statBuf), 0, "masterFD must be closed on fcntl failure")
        XCTAssertNotEqual(fstat(fdBox.slaveFD, &statBuf), 0, "slaveFD must be closed on fcntl failure")
    }

    /// R2: Proves that closeMaster() returns errno on close failure, and returns nil on subsequent calls.
    func testCloseMasterReturnsErrnoOnCloseFailure() throws {
        let handle = ProcessHandle(pid: 1234, startTime: Date(), startTimeMicros: 1000, executablePath: "/bin/sh")
        let child = AgyLaunchedChild(
            handle: handle,
            masterFD: 42,
            closeFn: { _ in -1 },
            errnoProvider: { EIO }
        )

        let err = child.closeMaster()
        XCTAssertEqual(err, EIO, "closeMaster() must return errno when close() fails")

        let secondErr = child.closeMaster()
        XCTAssertNil(secondErr, "subsequent closeMaster() calls must return nil (idempotent, already marked closed)")
    }

    /// R2: Proves that fcntl F_GETFL failure captures and reports descriptor cleanup failures when close() fails.
    func testFcntlGetflFailureReportsFailedDescriptorCleanupWhenCloseFails() throws {
        let binaryURL = try makeExecutable(named: "agy", contents: "#!/bin/sh\necho ok\n")
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])

        let launcher = AgyProcessLauncher(
            ptyOpener: { master, slave in
                master.pointee = 100
                slave.pointee = 101
                return 0
            },
            errnoProvider: { EBADF },
            fcntlFn: { fd, cmd, arg in
                if cmd == F_GETFL {
                    return -1
                }
                return fcntl(fd, cmd, arg)
            },
            closeFn: { _ in -1 }
        )

        XCTAssertThrowsError(
            try launcher.launch(
                request: AgyLaunchRequest(executable: binaryURL),
                resolver: resolver,
                processEnumerator: DarwinProcessEnumerator()
            )
        ) { error in
            guard case ReadFailure.unavailable(.providerSpawnFailed(let msg))? = error as? ReadFailure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(error)")
            }
            XCTAssertTrue(
                msg.contains("fcntl F_GETFL failed with errno \(EBADF)"),
                "Must report F_GETFL failure: \(msg)"
            )
            XCTAssertTrue(
                msg.contains("cleanup failures: close(slaveFD: 101) failed with errno \(EBADF), close(masterFD: 100) failed with errno \(EBADF)"),
                "Must report cleanup failures when close fails: \(msg)"
            )
        }
    }

    /// R2: Proves that fcntl F_SETFL failure captures and reports descriptor cleanup failures when close() fails.
    func testFcntlSetflFailureReportsFailedDescriptorCleanupWhenCloseFails() throws {
        let binaryURL = try makeExecutable(named: "agy", contents: "#!/bin/sh\necho ok\n")
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])

        let launcher = AgyProcessLauncher(
            ptyOpener: { master, slave in
                master.pointee = 100
                slave.pointee = 101
                return 0
            },
            errnoProvider: { EINVAL },
            fcntlFn: { fd, cmd, arg in
                if cmd == F_SETFL {
                    return -1
                }
                return 0
            },
            closeFn: { _ in -1 }
        )

        XCTAssertThrowsError(
            try launcher.launch(
                request: AgyLaunchRequest(executable: binaryURL),
                resolver: resolver,
                processEnumerator: DarwinProcessEnumerator()
            )
        ) { error in
            guard case ReadFailure.unavailable(.providerSpawnFailed(let msg))? = error as? ReadFailure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(error)")
            }
            XCTAssertTrue(
                msg.contains("fcntl F_SETFL failed with errno \(EINVAL)"),
                "Must report F_SETFL failure: \(msg)"
            )
            XCTAssertTrue(
                msg.contains("cleanup failures: close(slaveFD: 101) failed with errno \(EINVAL), close(masterFD: 100) failed with errno \(EINVAL)"),
                "Must report cleanup failures when close fails: \(msg)"
            )
        }
    }

    /// R3: Proves that drain() treats EINTR as a nonterminal retry condition rather than
    /// terminating the loop, retrying until reaching true EOF.
    func testDrainRetriesOnEintrAndTerminatesOnEof() throws {
        let handle = ProcessHandle(pid: 1234, startTime: Date(), startTimeMicros: 1000, executablePath: "/bin/sh")
        let callCount = ObservedInt32Box()
        callCount.value = 0

        let child = AgyLaunchedChild(
            handle: handle,
            masterFD: 42,
            readFn: { fd, buf, count in
                let current = callCount.value
                callCount.value = current + 1
                if current < 2 {
                    return -1
                }
                return 0 // EOF
            },
            closeFn: { _ in 0 },
            errnoProvider: {
                if callCount.value <= 2 {
                    return EINTR
                }
                return 0
            }
        )

        let result = child.drain()
        XCTAssertEqual(result.termination, .eof, "drain() must return .eof on true EOF")
        XCTAssertEqual(callCount.value, 3, "drain() must have retried through both EINTR occurrences to reach EOF")
    }

    /// R3: Proves that drain() terminates with .hangup when the PTY slave is closed (EIO on macOS).
    func testDrainReturnsHangupOnPtySlaveClosedEio() throws {
        let handle = ProcessHandle(pid: 1234, startTime: Date(), startTimeMicros: 1000, executablePath: "/bin/sh")
        let child = AgyLaunchedChild(
            handle: handle,
            masterFD: 42,
            readFn: { _, _, _ in -1 },
            closeFn: { _ in 0 },
            errnoProvider: { EIO }
        )

        let result = child.drain()
        XCTAssertEqual(result.termination, .hangup, "drain() must return .hangup on EIO (macOS PTY slave closed)")
    }

    /// R3: Proves that drain() terminates with .abnormal(errno) on terminal errors such as EBADF.
    func testDrainReturnsAbnormalOnEbadf() throws {
        let handle = ProcessHandle(pid: 1234, startTime: Date(), startTimeMicros: 1000, executablePath: "/bin/sh")
        let child = AgyLaunchedChild(
            handle: handle,
            masterFD: 42,
            readFn: { _, _, _ in -1 },
            closeFn: { _ in 0 },
            errnoProvider: { EBADF }
        )

        let result = child.drain()
        XCTAssertEqual(result.termination, .abnormal(errno: EBADF), "drain() must return .abnormal with errno on EBADF")
    }

    // MARK: - R1 Launcher Cleanup Tests

    func testExecFailureReportsFailedDescriptorCleanupWhenCloseFails() throws {
        let binaryURL = try makeExecutable(named: "agy", contents: "\u{0}not a program\n")
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])

        let launcher = AgyProcessLauncher(
            errnoProvider: { EBADF },
            closeFn: { _ in -1 }
        )
        XCTAssertThrowsError(
            try launcher.launch(
                request: AgyLaunchRequest(executable: binaryURL),
                resolver: resolver,
                processEnumerator: DarwinProcessEnumerator()
            )
        ) { error in
            guard case ReadFailure.unavailable(.providerSpawnFailed(let msg))? = error as? ReadFailure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(error)")
            }
            XCTAssertTrue(msg.contains("process execution failed"), "must report process execution failed: \(msg)")
            XCTAssertTrue(msg.contains("cleanup failures: close(slaveFD:"), "must report slaveFD close failure: \(msg)")
            XCTAssertTrue(msg.contains("close(masterFD:"), "must report masterFD close failure: \(msg)")
            XCTAssertTrue(msg.contains("failed with errno \(EBADF)"), "must name close failure errno: \(msg)")
        }
    }

    func testParentSlaveCloseFailureDoesNotAbortLaunchAndStoresCloseErrnoOnChild() throws {
        let binaryURL = try makeExecutable(named: "agy", contents: "#!/bin/sh\nread line\n")
        var childPID: pid_t?
        defer {
            if let pid = childPID { kill(pid, SIGKILL) }
        }
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let closeCount = ObservedInt32Box()
        closeCount.value = 0

        let launcher = AgyProcessLauncher(
            errnoProvider: { EIO },
            closeFn: { fd in
                let count = closeCount.value
                closeCount.value = count + 1
                if count == 0 {
                    // Fail the first close call, which is the parent closing slaveFD
                    return -1
                }
                return Darwin.close(fd)
            }
        )

        final class Enumerator: ProcessEnumerator, Sendable {
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
                let allPIDs = try DarwinProcessEnumerator.runPIDs { proc_listallpids($0, $1) }
                return allPIDs.map { pid in
                    ProcessHandle(pid: pid, startTime: Date(), startTimeMicros: 1000, executablePath: path)
                }
            }
            func isAlive(_ process: ProcessHandle) throws -> Bool { true }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let child = try launcher.launch(
            request: AgyLaunchRequest(executable: binaryURL),
            resolver: resolver,
            processEnumerator: Enumerator()
        )
        childPID = child.handle.pid

        XCTAssertEqual(child.slaveCloseErrno, EIO, "child must carry slave close errno out of launch()")
        XCTAssertGreaterThan(child.handle.pid, 0, "launched child must have a valid PID")
    }

    func testInspectionFailureReportsFailedDescriptorCleanupWhenCloseFails() throws {
        let binaryURL = try makeExecutable(named: "agy", contents: "#!/bin/sh\nread line\n")
        defer {
            let procs = (try? DarwinProcessEnumerator().processes(matchingExecutable: binaryURL.path)) ?? []
            for p in procs { kill(p.pid, SIGKILL) }
        }
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])

        struct InspectionBroken: Error {}
        final class ThrowingEnum: ProcessEnumerator, Sendable {
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { throw InspectionBroken() }
            func isAlive(_ process: ProcessHandle) throws -> Bool { throw InspectionBroken() }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let closeCount = ObservedInt32Box()
        closeCount.value = 0
        let launcher = AgyProcessLauncher(
            errnoProvider: { EBADF },
            closeFn: { fd in
                let count = closeCount.value
                closeCount.value = count + 1
                if count == 0 {
                    // Parent slaveFD close succeeds
                    return Darwin.close(fd)
                }
                // masterFD close fails
                return -1
            }
        )

        XCTAssertThrowsError(
            try launcher.launch(
                request: AgyLaunchRequest(executable: binaryURL),
                resolver: resolver,
                processEnumerator: ThrowingEnum()
            )
        ) { error in
            guard case ReadFailure.transport(let msg)? = error as? ReadFailure else {
                return XCTFail("Expected .transport, got \(error)")
            }
            XCTAssertTrue(msg.contains("process inspection failed"), "must report inspection failure: \(msg)")
            XCTAssertTrue(msg.contains("closure of owned PTY master was attempted"), "must report master closure attempted: \(msg)")
            XCTAssertTrue(msg.contains("cleanup failures: close(masterFD:"), "must aggregate master close failure: \(msg)")
            XCTAssertTrue(msg.contains("failed with errno \(EBADF)"), "must report errno \(EBADF): \(msg)")
        }
    }

    func testLaunchedPIDNotFoundReportsFailedDescriptorCleanupWhenCloseFails() throws {
        let binaryURL = try makeExecutable(named: "agy", contents: "#!/bin/sh\nread line\n")
        defer {
            let procs = (try? DarwinProcessEnumerator().processes(matchingExecutable: binaryURL.path)) ?? []
            for p in procs { kill(p.pid, SIGKILL) }
        }
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])

        final class EmptyEnum: ProcessEnumerator, Sendable {
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [] }
            func isAlive(_ process: ProcessHandle) throws -> Bool { false }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let closeCount = ObservedInt32Box()
        closeCount.value = 0
        let launcher = AgyProcessLauncher(
            errnoProvider: { EBADF },
            closeFn: { fd in
                let count = closeCount.value
                closeCount.value = count + 1
                if count == 0 {
                    // Parent slaveFD close succeeds
                    return Darwin.close(fd)
                }
                // masterFD close fails
                return -1
            }
        )

        XCTAssertThrowsError(
            try launcher.launch(
                request: AgyLaunchRequest(executable: binaryURL),
                resolver: resolver,
                processEnumerator: EmptyEnum()
            )
        ) { error in
            guard case ReadFailure.unavailable(.providerSpawnFailed(let msg))? = error as? ReadFailure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(error)")
            }
            XCTAssertTrue(msg.contains("not found"), "must report PID not found: \(msg)")
            XCTAssertTrue(msg.contains("closure of owned PTY master was attempted"), "must report master closure attempted: \(msg)")
            XCTAssertTrue(msg.contains("cleanup failures: close(masterFD:"), "must aggregate master close failure: \(msg)")
            XCTAssertTrue(msg.contains("failed with errno \(EBADF)"), "must report errno \(EBADF): \(msg)")
        }
    }

    func testLauncherPassesExactCsrfFlagAndRetainsToken() throws {
        let argsFile = tempDir.appendingPathComponent("args.txt")
        let script = """
        #!/bin/sh
        for arg in "$@"; do
            echo "$arg" >> "\(argsFile.path)"
        done
        read line
        """
        let binaryURL = try makeExecutable(named: "agy", contents: script)
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let rawNonce = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let token = SecretString(rawNonce)

        final class ScriptEnumerator: ProcessEnumerator, Sendable {
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
                let allPIDs = try DarwinProcessEnumerator.runPIDs { proc_listallpids($0, $1) }
                return allPIDs.map { pid in
                    ProcessHandle(pid: pid, startTime: Date(), startTimeMicros: 1000, executablePath: path)
                }
            }
            func isAlive(_ process: ProcessHandle) throws -> Bool { true }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let launcher = AgyProcessLauncher()
        let child = try launcher.launch(
            request: AgyLaunchRequest(executable: binaryURL, csrfToken: token),
            resolver: resolver,
            processEnumerator: ScriptEnumerator()
        )
        defer {
            _ = child.closeMaster()
            kill(child.handle.pid, SIGKILL)
        }

        // 1. Assert child retained the exact token
        XCTAssertEqual(child.csrfToken?.reveal(), rawNonce, "AgyLaunchedChild must retain the request CSRF token")

        // 2. Read recorded arguments
        var capturedArgs: [String] = []
        // Up to 5 s, not 0.5 s: the first exec of a freshly written script costs 380–460 ms on this Mac
        // (macOS assesses new executables; measured 16 Sep 2026, second exec 18 ms), so a 0.5 s budget
        // failed once under the Xcode 27 full run while the arguments were arriving correctly.
        for _ in 0..<500 {
            if let content = try? String(contentsOf: argsFile, encoding: .utf8), !content.isEmpty {
                capturedArgs = content.components(separatedBy: "\n").filter { !$0.isEmpty }
                if capturedArgs.count >= 2 { break }
            }
            usleep(10_000)
        }

        // Exactly two arguments: flag and value
        XCTAssertEqual(capturedArgs.count, 2, "Expected exactly 2 arguments passed to process, got: \(capturedArgs)")
        guard capturedArgs.count == 2 else { return }
        XCTAssertEqual(capturedArgs[0], "--csrf_token", "First argument must be exact flag '--csrf_token'")
        XCTAssertEqual(capturedArgs[1], rawNonce, "Second argument must be exact nonce value")
    }

    func testLauncherRejectsMalformedCsrfTokens() throws {
        let binaryURL = try makeExecutable(named: "agy-invalid", contents: "#!/bin/sh\nread line\n")
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = AgyProcessLauncher()

        final class ThrowingEnumerator: ProcessEnumerator, Sendable {
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
                XCTFail("Must not reach process inspection when token is malformed")
                return []
            }
            func isAlive(_ process: ProcessHandle) throws -> Bool { false }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let invalidNonces = [
            "", // empty
            "0123456789abcdef", // too short (16 chars)
            "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcde", // 63 chars
            "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0", // 65 chars
            "0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef", // uppercase hex
            "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdeg", // non-hex 'g'
            "0123456789abcdef 123456789abcdef0123456789abcdef0123456789abcdef", // space
            "0123456789abcdef\n123456789abcdef0123456789abcdef0123456789abcdef" // newline
        ]

        for invalid in invalidNonces {
            XCTAssertThrowsError(
                try launcher.launch(
                    request: AgyLaunchRequest(executable: binaryURL, csrfToken: SecretString(invalid)),
                    resolver: resolver,
                    processEnumerator: ThrowingEnumerator()
                ),
                "Should reject invalid nonce '\(invalid)'"
            ) { error in
                guard case ReadFailure.unavailable(.providerSpawnFailed(let msg))? = error as? ReadFailure else {
                    return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(error)")
                }
                XCTAssertEqual(msg, "Antigravity spawn failed: invalid CSRF token")
            }
        }
    }

    func testLauncherPermitsLegacyNilCsrfToken() throws {
        let legacyDir = tempDir.appendingPathComponent("legacy-subdir")
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        let argsFile = legacyDir.appendingPathComponent("legacy-args.txt")
        let script = """
        #!/bin/sh
        echo "count: $#" > "\(argsFile.path)"
        read line
        """
        let binaryURL = legacyDir.appendingPathComponent("agy")
        try script.write(to: binaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])

        final class ScriptEnumerator: ProcessEnumerator, Sendable {
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
                let allPIDs = try DarwinProcessEnumerator.runPIDs { proc_listallpids($0, $1) }
                return allPIDs.map { pid in
                    ProcessHandle(pid: pid, startTime: Date(), startTimeMicros: 1000, executablePath: path)
                }
            }
            func isAlive(_ process: ProcessHandle) throws -> Bool { true }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let launcher = AgyProcessLauncher()
        let child = try launcher.launch(
            request: AgyLaunchRequest(executable: binaryURL, csrfToken: nil),
            resolver: resolver,
            processEnumerator: ScriptEnumerator()
        )
        defer {
            _ = child.closeMaster()
            kill(child.handle.pid, SIGKILL)
        }
        XCTAssertNil(child.csrfToken, "Legacy request must produce nil csrfToken on child")
        var recorded = ""
        // 5 s for the same first-exec assessment cost as testLauncherPassesExactCsrfFlagAndRetainsToken.
        for _ in 0..<500 {
            if let content = try? String(contentsOf: argsFile, encoding: .utf8), !content.isEmpty {
                recorded = content.trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
            usleep(10_000)
        }
        XCTAssertEqual(recorded, "count: 0", "Legacy nil token must pass empty arguments to process")
    }

    func testLauncherRejectsNonEmptyArgumentsEvenWithCsrfToken() throws {
        let binaryURL = try makeExecutable(named: "agy-args", contents: "#!/bin/sh\nread line\n")
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = AgyProcessLauncher()
        let validNonce = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

        final class ThrowingEnumerator: ProcessEnumerator, Sendable {
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [] }
            func isAlive(_ process: ProcessHandle) throws -> Bool { false }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        XCTAssertThrowsError(
            try launcher.launch(
                request: AgyLaunchRequest(
                    executable: binaryURL,
                    arguments: ["--prompt", "hello"],
                    csrfToken: SecretString(validNonce)
                ),
                resolver: resolver,
                processEnumerator: ThrowingEnumerator()
            )
        ) { error in
            guard case ReadFailure.unavailable(.providerSpawnFailed(let msg))? = error as? ReadFailure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(error)")
            }
            XCTAssertTrue(msg.contains("non-empty arguments rejected"))
        }
    }
}

/// Records the two descriptors a fake `openpty` handed out, so a test can assert they were closed.
/// `@unchecked` because the invariant is the `NSLock` below, which the compiler cannot see.
private final class FDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _masterFD: Int32 = -1
    private var _slaveFD: Int32 = -1

    func record(master: Int32, slave: Int32) {
        lock.lock()
        defer { lock.unlock() }
        _masterFD = master
        _slaveFD = slave
    }

    var masterFD: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return _masterFD
    }

    var slaveFD: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return _slaveFD
    }
}

/// One `Int32` observed from a background thread. Separate from `FDBox` on purpose: the race test
/// records a flag and a byte count, and storing those in a type whose fields are named `masterFD`
/// and `slaveFD` reads as a descriptor when it is nothing of the kind.
/// `@unchecked` because the invariant is the `NSLock`, which the compiler cannot see.
private final class ObservedInt32Box: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Int32 = -1

    var value: Int32 {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _value = newValue
        }
    }
}
