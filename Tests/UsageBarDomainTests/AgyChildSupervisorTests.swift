import XCTest
import Foundation
@testable import UsageBarDomain
@testable import UsageBarRuntime
@testable import UsageBarProviders

private func validQuotaSummaryJSON() -> Data {
    let json = """
    {
      "response": {
        "groups": [
          {
            "displayName": "Gemini Models",
            "buckets": [
              {
                "bucketId": "gemini-weekly",
                "displayName": "Weekly Limit Remaining",
                "window": "weekly",
                "remainingFraction": 0.95,
                "resetTime": "2026-08-25T00:42:22Z"
              },
              {
                "bucketId": "gemini-5h",
                "displayName": "Five Hour Limit Remaining",
                "window": "5h",
                "remainingFraction": 0.97,
                "resetTime": "2026-08-21T05:29:20Z"
              }
            ]
          },
          {
            "displayName": "Claude and GPT models",
            "buckets": [
              {
                "bucketId": "3p-weekly",
                "displayName": "Weekly Limit Remaining",
                "window": "weekly",
                "remainingFraction": 1.0,
                "resetTime": "2026-08-28T00:36:04Z"
              },
              {
                "bucketId": "3p-5h",
                "displayName": "Five Hour Limit Remaining",
                "window": "5h",
                "remainingFraction": 1.0,
                "resetTime": "2026-08-21T05:36:04Z"
              }
            ]
          }
        ]
      }
    }
    """
    return Data(json.utf8)
}

final class FakeProcessLauncher: AgyProcessLaunching, @unchecked Sendable {
    var launchCount = 0
    var launchedPid: pid_t = 9999
    var shouldFailLaunch = false
    var launchFailure: Error = ReadFailure.unavailable(.providerSpawnFailed("Simulated launch failure"))
    var launchedHandle: ProcessHandle?
    var onLaunch: (@Sendable () -> Void)?
    /// The PTY master handed to the supervisor, so a test can prove cleanup closed it.
    var lastMasterFD: Int32?
    var slaveCloseErrno: Int32?
    var lastLaunchRequest: AgyLaunchRequest?

    func launch(
        request: AgyLaunchRequest,
        resolver: AgyBinaryResolver,
        processEnumerator: any ProcessEnumerator
    ) throws -> AgyLaunchedChild {
        launchCount += 1
        lastLaunchRequest = request
        if shouldFailLaunch {
            throw launchFailure
        }
        onLaunch?()
        var masterFD: Int32 = 0
        var slaveFD: Int32 = 0
        guard openpty(&masterFD, &slaveFD, nil, nil, nil) == 0 else {
            throw ReadFailure.unavailable(.providerSpawnFailed("openpty failed"))
        }
        close(slaveFD)
        // Mirror the production non-blocking guarantee. `drain()` holds its lock across `read()`, so a
        // blocking descriptor here would hang the suite rather than fail it. Ignoring the `fcntl` result
        // is the exact defect N2 removed from the launcher; do not reintroduce it in the fake.
        let flags = fcntl(masterFD, F_GETFL, 0)
        guard flags >= 0 else {
            let err = errno
            close(masterFD)
            throw ReadFailure.unavailable(
                .providerSpawnFailed("fake launcher fcntl F_GETFL failed with errno \(err) on masterFD \(masterFD)")
            )
        }
        guard fcntl(masterFD, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            let err = errno
            close(masterFD)
            throw ReadFailure.unavailable(
                .providerSpawnFailed("fake launcher fcntl F_SETFL failed with errno \(err) on masterFD \(masterFD)")
            )
        }
        let handle = launchedHandle ?? ProcessHandle(
            pid: launchedPid,
            startTime: Date(),
            startTimeMicros: 1000,
            executablePath: request.executable.path
        )
        lastMasterFD = masterFD
        return AgyLaunchedChild(
            handle: handle,
            masterFD: masterFD,
            slaveCloseErrno: slaveCloseErrno,
            csrfToken: request.csrfToken
        )
    }
}

final class FakeChildOwnershipStore: AgyChildOwnershipStoring, @unchecked Sendable {
    private let lock = NSLock()
    var savedRecord: AgyChildRecord?
    var shouldFailSave = false
    var failSaveAfterWriting = false
    var deleteCount = 0
    var onSave: (@Sendable () -> Void)?

    func save(_ record: AgyChildRecord) throws {
        lock.lock()
        defer { lock.unlock() }
        if shouldFailSave {
            throw NSError(domain: "test", code: 1, userInfo: nil)
        }
        savedRecord = record
        onSave?()
        if failSaveAfterWriting {
            throw NSError(domain: "test", code: 2, userInfo: [NSLocalizedDescriptionKey: "simulated chmod failure after inode write"])
        }
    }

    func load() -> AgyChildRecord? {
        lock.lock()
        defer { lock.unlock() }
        return savedRecord
    }

    func delete() {
        lock.lock()
        defer { lock.unlock() }
        savedRecord = nil
        deleteCount += 1
    }
}

final class SupervisorFakeProcessEnumerator: ProcessEnumerator, @unchecked Sendable {
    private let lock = NSLock()
    var matchingProcesses: [ProcessHandle] = []
    var aliveMap: [ProcessHandle: Bool] = [:]
    var isAliveError: Error?
    var aliveSequence: [Bool]?
    var isAliveErrors: [Error?]?

    func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
        lock.lock(); defer { lock.unlock() }
        return matchingProcesses.filter { $0.executablePath == path }
    }

    func isAlive(_ process: ProcessHandle) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        if var errs = isAliveErrors, !errs.isEmpty {
            let nextErr = errs.removeFirst()
            isAliveErrors = errs
            if let nextErr { throw nextErr }
        }
        if let isAliveError { throw isAliveError }
        if var seq = aliveSequence, !seq.isEmpty {
            let next = seq.removeFirst()
            aliveSequence = seq
            return next
        }
        return aliveMap[process] ?? false
    }

    func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? {
        nil
    }
}

final class SupervisorFakeListeningPortEnumerator: ListeningPortEnumerator, @unchecked Sendable {
    private let lock = NSLock()
    var portsByProcess: [ProcessHandle: [Int]] = [:]

    func listeningTCPPorts(for process: ProcessHandle) throws -> [Int] {
        lock.lock(); defer { lock.unlock() }
        return portsByProcess[process] ?? []
    }
}

final class FakeLoopbackClient: AntigravityLoopbackClient, @unchecked Sendable {
    var quotaResult: Result<Data, Error> = .failure(ReadFailure.transport("No mock data"))
    var receivedCsrfTokens: [SecretString?] = []
    private let clientLock = NSLock()

    private func recordToken(_ token: SecretString?) {
        clientLock.lock()
        defer { clientLock.unlock() }
        receivedCsrfTokens.append(token)
    }

    func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool {
        return true
    }

    func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
        recordToken(csrfToken)
        return try quotaResult.get()
    }
}

/// Collects cleanup-failure reports so a test can assert what an operator would have been told.
final class ReportCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func record(_ message: String) { lock.lock(); defer { lock.unlock() }; stored.append(message) }
    var messages: [String] { lock.lock(); defer { lock.unlock() }; return stored }
}

/// Holds a supervisor that is constructed *after* the closure needing it is installed.
///
/// The two concurrent-shutdown tests install an `onSave` hook that must call `shutdown()` on a
/// supervisor which does not exist until the next statement. Capturing a `var` for that is a
/// warning today and an error under the Swift 6 language mode, so the reference goes in a box.
final class SupervisorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: AgyChildSupervisor?
    var value: AgyChildSupervisor? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}

final class SignalCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var signals: [(pid_t, Int32)] = []

    func record(pid: pid_t, signal: Int32) {
        lock.lock()
        defer { lock.unlock() }
        signals.append((pid, signal))
    }

    var recorded: [(pid_t, Int32)] {
        lock.lock()
        defer { lock.unlock() }
        return signals
    }
}

final class SupervisorTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<ProviderReading, Error>?
    private var isCancelled = false

    func set(_ task: Task<ProviderReading, Error>) {
        lock.lock()
        defer { lock.unlock() }
        self.task = task
        if isCancelled {
            task.cancel()
        }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        isCancelled = true
        task?.cancel()
    }
}

final class MessageCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    func record(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        messages.append(message)
    }

    var recorded: [String] {
        lock.lock()
        defer { lock.unlock() }
        return messages
    }
}

final class AgyChildSupervisorTests: XCTestCase {
    private var tempDir: URL!
    private var binaryURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-sup-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        binaryURL = tempDir.appendingPathComponent("agy")
        let script = "#!/bin/sh\necho ok\n"
        try script.write(to: binaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    /// Rewritten by the Lead 2026-09-03 after Codex showed the original proved nothing: it set
    /// `aliveMap[handle] = false`, so `terminateProcess` returned at its first liveness guard
    /// without signalling, and the test asserted only the message text. Deleting the production
    /// termination call left it green.
    ///
    /// This version keeps the child alive until it is signalled, so the production continuation
    /// actually runs, and asserts the three things that matter: the child was signalled, the PTY
    /// master was closed, and the caller's own cause survived rather than being replaced.
    func testPersistenceFailureSignalsChildClosesDescriptorAndKeepsItsOwnCause() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        store.shouldFailSave = true

        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        /// Alive for the pre-SIGTERM identity check, dead immediately after, so termination runs to
        /// completion instead of short-circuiting before it signals anything.
        final class AliveUntilSignalledEnum: ProcessEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            let handle: ProcessHandle
            init(handle: ProcessHandle) { self.handle = handle }
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [handle] }
            func isAlive(_ process: ProcessHandle) throws -> Bool {
                lock.lock(); defer { lock.unlock() }
                calls += 1
                return calls == 1
            }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let signalCollector = SignalCollector()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: AliveUntilSignalledEnum(handle: handle),
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            shutdownTimeout: 0.05,
            signalSender: { pid, sig in
                signalCollector.record(pid: pid, signal: sig)
                return 0
            }
        )

        do {
            _ = try await supervisor.read()
            XCTFail("Expected throw on persistence failure")
        } catch let failure as ReadFailure {
            guard case .unavailable(.providerSpawnFailed(let detail)) = failure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(failure)")
            }
            XCTAssertTrue(
                detail.contains("ownership record save failed"),
                "the save failure is the operator's actual cause and must not be replaced by a cleanup error: \(detail)"
            )
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(
            signalCollector.recorded.filter { $0.1 == SIGTERM }.count, 1,
            "the child must actually be signalled — asserting only the message let the production termination call be deleted"
        )

        let master = try XCTUnwrap(launcher.lastMasterFD)
        XCTAssertEqual(
            fcntl(master, F_GETFD), -1,
            "the PTY master must be closed even on the failure path, or the descriptor leaks"
        )
    }

    /// Both the ownership save and the cleanup fail. The operator must be told about both, because
    /// the reason the child could not be recorded and the reason it could not be killed are
    /// different problems with different fixes — and one of them means a live unrecorded child.
    /// Without this the compound path was unexercised and the last error could silently win.
    func testPersistenceFailureWithFailingCleanupReportsBothCauses() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        store.shouldFailSave = true

        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        struct InspectionBroken: Error {}

        /// Alive for the launch path, then inspection throws, so termination itself fails.
        final class InspectionFailsDuringCleanupEnum: ProcessEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            let handle: ProcessHandle
            init(handle: ProcessHandle) { self.handle = handle }
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [handle] }
            func isAlive(_ process: ProcessHandle) throws -> Bool {
                lock.lock(); defer { lock.unlock() }
                calls += 1
                if calls == 1 { return true }
                throw InspectionBroken()
            }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: InspectionFailsDuringCleanupEnum(handle: handle),
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            shutdownTimeout: 0.05,
            signalSender: { _, _ in 0 }
        )

        do {
            _ = try await supervisor.read()
            XCTFail("Expected throw on persistence failure")
        } catch let failure as ReadFailure {
            guard case .unavailable(.providerSpawnFailed(let detail)) = failure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(failure)")
            }
            XCTAssertTrue(
                detail.contains("ownership record save failed"),
                "the primary cause must survive: \(detail)"
            )
            XCTAssertTrue(
                detail.contains("cleanup failed"),
                "the cleanup failure must also be reported — a child may still be running: \(detail)"
            )
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let master = try XCTUnwrap(launcher.lastMasterFD)
        XCTAssertEqual(
            fcntl(master, F_GETFD), -1,
            "the descriptor must be closed even when termination throws"
        )
    }

    /// The two readiness-death causes are distinct strings at `AgyChildSupervisor.swift:385` and
    /// `:439`, and Codex found neither was asserted anywhere. Dying *during* the probe and dying
    /// *before the deadline* are different events — the first means the child failed immediately,
    /// the second that it survived long enough to look healthy — and an operator reading
    /// `agent.log` needs to tell them apart. Collapsing either into the other now fails.
    func testChildDeathDuringReadinessProbeHasItsOwnDiagnostic() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = false // dead at the very first readiness liveness check

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            readinessTimeout: 1.0,
            shutdownTimeout: 0.05,
            signalSender: { _, _ in 0 }
        )

        do {
            _ = try await supervisor.read()
            XCTFail("Expected a spawn failure when the child dies during the readiness probe")
        } catch let failure as ReadFailure {
            guard case .unavailable(.providerSpawnFailed(let detail)) = failure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(failure)")
            }
            XCTAssertTrue(
                detail.contains("died during readiness probe"),
                "must not collapse into the deadline wording or a generic spawn failure: \(detail)"
            )
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // Two tests, one per catch, deliberately. A single test covering both would leave the same hole
    // the terminateProcess guards had: one site proved, its neighbour silently unguarded.

    /// The in-memory-child cleanup path: inspection throws while terminating a child the supervisor
    /// is actively holding. The record must survive *and* somebody must be told.
    func testCleanupFailureWithActiveChildIsReported() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: 4321, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        struct InspectionBroken: Error {}
        final class BreaksOnTerminationEnum: ProcessEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            let handle: ProcessHandle
            init(handle: ProcessHandle) { self.handle = handle }
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [handle] }
            func isAlive(_ process: ProcessHandle) throws -> Bool {
                lock.lock(); defer { lock.unlock() }
                calls += 1
                if calls <= 2 { return true }
                throw InspectionBroken()
            }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let reports = ReportCollector()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: BreaksOnTerminationEnum(handle: handle),
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            shutdownTimeout: 0.05,
            signalSender: { _, _ in 0 },
            onCleanupFailure: { reports.record($0) }
        )

        _ = try? await supervisor.read()
        await supervisor.terminateActiveChild()

        let messages = reports.messages
        XCTAssertEqual(messages.count, 1, "a failed cleanup must be reported exactly once, got \(messages)")
        let message = try XCTUnwrap(messages.first)
        XCTAssertTrue(message.contains("4321"), "the report must name the pid so it can be found by hand: \(message)")
        XCTAssertTrue(message.contains(canonicalPath), "the report must name the executable: \(message)")
        XCTAssertNotNil(store.load(), "the record must still be kept — reporting must not change that")
    }

    /// The recorded-orphan cleanup path: no in-memory child, a record on disk, and inspection fails
    /// while trying to establish whether the recorded process is still alive.
    func testCleanupFailureWithRecordedOrphanIsReported() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        try store.save(AgyChildRecord(pid: 8765, startTimeMicros: 2000, executablePath: canonicalPath))

        struct InspectionBroken: Error {}
        final class AlwaysThrowsEnum: ProcessEnumerator, @unchecked Sendable {
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { throw InspectionBroken() }
            func isAlive(_ process: ProcessHandle) throws -> Bool { throw InspectionBroken() }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let reports = ReportCollector()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: AlwaysThrowsEnum(),
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            shutdownTimeout: 0.05,
            signalSender: { _, _ in 0 },
            onCleanupFailure: { reports.record($0) }
        )

        await supervisor.terminateActiveChild()

        let messages = reports.messages
        XCTAssertEqual(messages.count, 1, "the recorded-orphan path must report too, got \(messages)")
        let message = try XCTUnwrap(messages.first)
        XCTAssertTrue(message.contains("8765"), "the report must name the recorded pid: \(message)")
        XCTAssertNotNil(store.load(), "the record must be kept when death cannot be established")
    }

    func testReadinessTimesOutWithProviderNotReadyWhenNoPort() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()

        let procEnum = SupervisorFakeProcessEnumerator()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess = [:] // No ports

        let client = FakeLoopbackClient()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 0.05
        )

        do {
            _ = try await supervisor.read()
            XCTFail("Expected throw on missing port")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .unavailable(.providerNotReady))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testStartupReapsMatchingRecordedOrphan() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path

        // Seed recorded orphan
        let orphanHandle = ProcessHandle(pid: 8888, startTime: Date(), startTimeMicros: 5000, executablePath: canonicalPath)
        store.savedRecord = AgyChildRecord(pid: 8888, startTimeMicros: 5000, executablePath: canonicalPath)

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [orphanHandle]
        procEnum.aliveMap[orphanHandle] = false // Dies upon SIGTERM

        let portEnum = SupervisorFakeListeningPortEnumerator()
        let client = FakeLoopbackClient()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            shutdownTimeout: 0.01
        )

        try await supervisor.performStartupReapIfNeeded()
        XCTAssertNil(store.load(), "Ownership record must be deleted after startup reap")
    }

    func testStartupLeavesNonMatchingOrphanUntouched() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path

        // Seed recorded orphan with different startTimeMicros
        store.savedRecord = AgyChildRecord(pid: 8888, startTimeMicros: 5000, executablePath: canonicalPath)

        let procEnum = SupervisorFakeProcessEnumerator()
        let liveNonMatch = ProcessHandle(pid: 8888, startTime: Date(), startTimeMicros: 5001, executablePath: canonicalPath)
        procEnum.matchingProcesses = [liveNonMatch]
        procEnum.aliveMap[liveNonMatch] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        let client = FakeLoopbackClient()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            shutdownTimeout: 0.01
        )

        try await supervisor.performStartupReapIfNeeded()
        XCTAssertNil(store.load(), "Mismatched ownership record must be cleared")
        XCTAssertTrue(try procEnum.isAlive(liveNonMatch), "Non-matching live process must not be killed")
    }

    func testRecordDeletionRequiresEstablishedDeathWhenInspectionFails() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path

        // Seed recorded orphan
        store.savedRecord = AgyChildRecord(pid: 8888, startTimeMicros: 5000, executablePath: canonicalPath)

        struct FailingProcEnum: ProcessEnumerator {
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
                throw ProcessInspectionError.enumerationFailed("proc_listpids failed")
            }
            func isAlive(_ process: ProcessHandle) throws -> Bool {
                throw ProcessInspectionError.enumerationFailed("proc_pidinfo failed")
            }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let portEnum = SupervisorFakeListeningPortEnumerator()
        let client = FakeLoopbackClient()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: FailingProcEnum(),
            portEnumerator: portEnum,
            loopbackClient: client,
            shutdownTimeout: 0.01
        )

        // 1. Startup reap must throw .transport on inspection failure
        do {
            try await supervisor.performStartupReapIfNeeded()
            XCTFail("Expected performStartupReapIfNeeded to throw when inspection fails")
        } catch let failure as ReadFailure {
            guard case .transport(let msg) = failure else {
                return XCTFail("Expected .transport, got \(failure)")
            }
            XCTAssertTrue(msg.contains("inspection failed"))
        }

        // 2. Record must NOT be deleted when death cannot be established
        XCTAssertNotNil(store.load(), "Record must NOT be deleted when death cannot be established")

        // 3. Gap 1 check: read() must NOT continue into spawn or overwrite the record
        do {
            _ = try await supervisor.read()
            XCTFail("read() must throw when startup inspection fails")
        } catch let failure as ReadFailure {
            guard case .transport(let msg) = failure else {
                return XCTFail("Expected .transport, got \(failure)")
            }
            XCTAssertTrue(msg.contains("inspection failed"))
        }

        XCTAssertEqual(launcher.launchCount, 0, "No child process should be launched after inspection failure")
        XCTAssertEqual(store.load()?.startTimeMicros, 5000, "Existing record must be preserved and not overwritten")
    }

    func testInspectionFailureDuringReadinessThrowsTransport() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        final class FlakyProcEnum: ProcessEnumerator, @unchecked Sendable {
            var calls = 0
            let handle: ProcessHandle
            init(handle: ProcessHandle) { self.handle = handle }

            func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
                return [handle]
            }
            func isAlive(_ process: ProcessHandle) throws -> Bool {
                calls += 1
                if calls > 1 {
                    throw ProcessInspectionError.enumerationFailed("libproc failed")
                }
                return true
            }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let procEnum = FlakyProcEnum(handle: handle)
        let portEnum = SupervisorFakeListeningPortEnumerator()
        let client = FakeLoopbackClient()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 0.5
        )

        do {
            _ = try await supervisor.read()
            XCTFail("Expected throw on inspection failure")
        } catch let failure as ReadFailure {
            guard case .transport(let msg) = failure else {
                return XCTFail("Expected .transport, got \(failure)")
            }
            XCTAssertTrue(msg.contains("inspection failed"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testWarmReadTriesMultiplePortsInSortedOrder() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50002, 50001] // Unsorted in input

        final class MultiPortClient: AntigravityLoopbackClient, @unchecked Sendable {
            var attemptedPorts: [Int] = []
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                attemptedPorts.append(port)
                if port == 50001 {
                    throw ReadFailure.transport("HTTP 500")
                }
                return validQuotaSummaryJSON()
            }
        }

        let client = MultiPortClient()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 2.0
        )

        // Cold read succeeds
        let reading1 = try await supervisor.read()
        XCTAssertEqual(reading1.windows.count, 4)
        let reading2 = try await supervisor.read()
        XCTAssertEqual(reading2.windows.count, 4)
        XCTAssertEqual(client.attemptedPorts, [50001, 50002, 50001, 50002], "Both cold readiness and warm read must try ports strictly in sorted order")
    }

    func testWarmReadEmitsDiagnosticWhenEarlierPortFailsAndLaterPortSucceeds() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001, 50002]

        final class DiagnosticMultiPortClient: AntigravityLoopbackClient, @unchecked Sendable {
            var isWarm = false
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken, onNetworkErrorCode: nil)
            }
            func retrieveUserQuotaSummary(
                port: Int,
                csrfToken: SecretString?,
                onNetworkErrorCode: (@Sendable (Int) -> Void)?
            ) async throws -> Data {
                if isWarm && port == 50001 {
                    onNetworkErrorCode?(-1004)
                    throw ReadFailure.transport("Antigravity loopback connection failed")
                }
                return validQuotaSummaryJSON()
            }
        }

        let client = DiagnosticMultiPortClient()
        final class SummaryRecorder: @unchecked Sendable {
            var summaries: [String] = []
            let lock = NSLock()
            func record(_ s: String) {
                lock.lock()
                defer { lock.unlock() }
                summaries.append(s)
            }
            func getSummaries() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return summaries
            }
        }
        let recorder = SummaryRecorder()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 2.0,
            onPortDiagnostic: { summary in recorder.record(summary) }
        )

        // Cold read succeeds on 50001
        let reading1 = try await supervisor.read()
        XCTAssertEqual(reading1.windows.count, 4)
        XCTAssertEqual(recorder.getSummaries().count, 0, "No failures during cold read must emit nothing")

        // Switch to warm failure on 50001
        client.isWarm = true
        let reading2 = try await supervisor.read()
        XCTAssertEqual(reading2.windows.count, 4, "Warm read succeeds on port 50002")
        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1, "Must emit exactly one summary for warm read with failed candidate port")
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=warm attempts=[port=50001,kind=transport,url=-1004,http=none] omitted=0"
        )
    }

    func testWarmReadEmitsDiagnosticAndPreservesLastErrorWhenAllPortsFail() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001, 50002]

        final class AllFailMultiPortClient: AntigravityLoopbackClient, @unchecked Sendable {
            var isWarm = false
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken, onNetworkErrorCode: nil)
            }
            func retrieveUserQuotaSummary(
                port: Int,
                csrfToken: SecretString?,
                onNetworkErrorCode: (@Sendable (Int) -> Void)?
            ) async throws -> Data {
                if !isWarm {
                    return validQuotaSummaryJSON()
                }
                if port == 50001 {
                    onNetworkErrorCode?(-1004)
                    throw ReadFailure.transport("Antigravity loopback connection failed")
                } else {
                    throw ReadFailure.invalidPayload("Malformed payload")
                }
            }
        }

        let client = AllFailMultiPortClient()
        final class SummaryRecorder: @unchecked Sendable {
            var summaries: [String] = []
            let lock = NSLock()
            func record(_ s: String) {
                lock.lock()
                defer { lock.unlock() }
                summaries.append(s)
            }
            func getSummaries() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return summaries
            }
        }
        let recorder = SummaryRecorder()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 2.0,
            onPortDiagnostic: { summary in recorder.record(summary) }
        )

        // Cold read succeeds
        _ = try await supervisor.read()

        // Warm read fails on all ports
        client.isWarm = true
        do {
            _ = try await supervisor.read()
            XCTFail("Expected failure")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "Malformed payload", "Exact last error must be preserved")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=warm attempts=[port=50001,kind=transport,url=-1004,http=none;port=50002,kind=invalidPayload,url=none,http=none] omitted=0"
        )
    }

    func testReadinessProbeEmitsDiagnosticForDeadlineAndUntypedFailures() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001, 50002, 50003]

        struct CustomUntypedError: Error {}

        final class MixedReadinessClient: AntigravityLoopbackClient, @unchecked Sendable {
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken, onNetworkErrorCode: nil)
            }
            func retrieveUserQuotaSummary(
                port: Int,
                csrfToken: SecretString?,
                onNetworkErrorCode: (@Sendable (Int) -> Void)?
            ) async throws -> Data {
                if port == 50001 {
                    // Cancellation-cooperative waiting client
                    while !Task.isCancelled {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    throw CancellationError()
                } else if port == 50002 {
                    throw CustomUntypedError()
                }
                return validQuotaSummaryJSON()
            }
        }

        let client = MixedReadinessClient()

        final class ReadinessDeadlineSleeper: Sleeper, @unchecked Sendable {
            var attemptTimeoutCalls = 0
            let lock = NSLock()
            func sleep(for duration: Duration) async throws {
                if duration > .seconds(10) {
                    // Idle timer: sleep normally
                    try await Task.sleep(for: duration)
                    return
                }
                if duration < .seconds(1) {
                    // Between-attempts loop sleep: yield briefly
                    try await Task.sleep(for: .milliseconds(10))
                    return
                }
                // Per-port attempt timeout:
                let call: Int = {
                    lock.lock()
                    defer { lock.unlock() }
                    attemptTimeoutCalls += 1
                    return attemptTimeoutCalls
                }()
                if call == 1 {
                    // Port 50001 timeout: return immediately so timeout task wins!
                    return
                } else {
                    // Subsequent port timeouts: wait so client task wins
                    try await Task.sleep(for: duration)
                }
            }
        }
        let sleeper = ReadinessDeadlineSleeper()

        final class SummaryRecorder: @unchecked Sendable {
            var summaries: [String] = []
            let lock = NSLock()
            func record(_ s: String) {
                lock.lock()
                defer { lock.unlock() }
                summaries.append(s)
            }
            func getSummaries() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return summaries
            }
        }
        let recorder = SummaryRecorder()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            sleeper: sleeper,
            readinessTimeout: 5.0,
            onPortDiagnostic: { summary in recorder.record(summary) }
        )

        let reading = try await supervisor.read()
        XCTAssertEqual(reading.windows.count, 4)

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=deadline,url=none,http=none;port=50002,kind=unknown,url=none,http=none] omitted=0"
        )
    }

    func testReadinessProbeEmitsRepeatedFailuresOnSinglePort() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001]

        let clock = TestWallClock()
        let sleeper = PollingAdvanceSleeper(clock: clock)

        final class RepeatedFailClient: AntigravityLoopbackClient, @unchecked Sendable {
            var attempt = 0
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken, onNetworkErrorCode: nil)
            }
            func retrieveUserQuotaSummary(
                port: Int,
                csrfToken: SecretString?,
                onNetworkErrorCode: (@Sendable (Int) -> Void)?
            ) async throws -> Data {
                attempt += 1
                if attempt <= 2 {
                    throw ReadFailure.transport("transport failure \(attempt)")
                }
                return validQuotaSummaryJSON()
            }
        }

        let client = RepeatedFailClient()
        final class SummaryRecorder: @unchecked Sendable {
            var summaries: [String] = []
            let lock = NSLock()
            func record(_ s: String) {
                lock.lock()
                defer { lock.unlock() }
                summaries.append(s)
            }
            func getSummaries() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return summaries
            }
        }
        let recorder = SummaryRecorder()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            wallClock: clock,
            sleeper: sleeper,
            readinessTimeout: 100.0,
            onPortDiagnostic: { summary in recorder.record(summary) }
        )

        let reading = try await supervisor.read()
        XCTAssertEqual(reading.windows.count, 4)

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=transport,url=none,http=none;port=50001,kind=transport,url=none,http=none] omitted=0"
        )
    }

    func testReadinessProbeWithMoreThanEightFailuresPreservesRequestSuccessAndCapsDiagnostics() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        let candidatePorts = Array(50001...50011) // 11 candidate ports
        portEnum.portsByProcess[handle] = candidatePorts

        final class ElevenPortClient: AntigravityLoopbackClient, @unchecked Sendable {
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken, onNetworkErrorCode: nil)
            }
            func retrieveUserQuotaSummary(
                port: Int,
                csrfToken: SecretString?,
                onNetworkErrorCode: (@Sendable (Int) -> Void)?
            ) async throws -> Data {
                if port < 50011 {
                    onNetworkErrorCode?(-1004)
                    throw ReadFailure.transport("transport failed on port \(port)")
                }
                return validQuotaSummaryJSON()
            }
        }

        let client = ElevenPortClient()
        final class SummaryRecorder: @unchecked Sendable {
            var summaries: [String] = []
            let lock = NSLock()
            func record(_ s: String) {
                lock.lock()
                defer { lock.unlock() }
                summaries.append(s)
            }
            func getSummaries() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return summaries
            }
        }
        let recorder = SummaryRecorder()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 5.0,
            onPortDiagnostic: { summary in recorder.record(summary) }
        )

        let reading = try await supervisor.read()
        XCTAssertEqual(reading.windows.count, 4, "Supervisor must successfully read from 11th port despite earlier capped failures")

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        guard let summary = summaries.first else {
            XCTFail("Summary expected")
            return
        }

        XCTAssertTrue(summary.hasPrefix("[AGY-PORT-FAILURES] phase=readiness attempts=["))
        XCTAssertTrue(summary.hasSuffix("] omitted=2"), "10 failures with cap of 8 must report omitted=2")

        let inner = summary
            .dropFirst("[AGY-PORT-FAILURES] phase=readiness attempts=[".count)
            .dropLast("] omitted=2".count)
        let records = inner.split(separator: ";")
        XCTAssertEqual(records.count, 8, "Must cap exactly at 8 attempts")
        guard records.count == 8 else { return }
        for i in 0..<8 {
            XCTAssertTrue(records[i].hasPrefix("port=\(50001 + i),kind=transport,url=-1004"), "Record \(i) must match attempt order")
        }
        XCTAssertLessThanOrEqual(summary.utf8.count, 2048, "Must be bounded within 2048 UTF-8 bytes")
    }

    func testCandidatePortCollectorBoundsAndSaturatingOmittedCount() throws {
        let collector = CandidatePortDiagnosticCollector(phase: "warm")

        // 10 attempts
        for i in 1...10 {
            collector.record(port: 50000 + i, error: ReadFailure.transport("fail"), urlCode: -1000 - i)
        }

        guard let summary = collector.buildSummary() else {
            XCTFail("Summary must be non-nil")
            return
        }

        XCTAssertTrue(summary.hasPrefix("[AGY-PORT-FAILURES] phase=warm attempts=["))
        XCTAssertTrue(summary.hasSuffix("] omitted=2"))

        // Assert 8 attempts in list
        let inner = summary
            .dropFirst("[AGY-PORT-FAILURES] phase=warm attempts=[".count)
            .dropLast("] omitted=2".count)
        let records = inner.split(separator: ";")
        XCTAssertEqual(records.count, 8, "Must retain exactly 8 records")

        // Test extreme values with 8 worst-case records and Int.max saturation
        let extremeCollector = CandidatePortDiagnosticCollector(
            phase: "readiness",
            initialOmittedCount: Int.max - 1
        )
        // 8 valid 5-digit ports (65528...65535 <= 65535) with both Int.min and Int.max url codes
        for i in 0..<8 {
            let port = 65528 + i
            let code = (i % 2 == 0) ? Int.min : Int.max
            extremeCollector.record(
                port: port,
                error: ReadFailure.unavailable(.authorizationNeededNotAsked),
                urlCode: code
            )
        }
        // 9th record increments to Int.max
        extremeCollector.record(
            port: 50001,
            error: ReadFailure.transport("fail"),
            urlCode: -1004
        )
        // 10th record tests saturation at Int.max without integer overflow
        extremeCollector.record(
            port: 50002,
            error: ReadFailure.transport("fail"),
            urlCode: -1004
        )

        guard let extremeSummary = extremeCollector.buildSummary() else {
            XCTFail("Extreme summary must be non-nil")
            return
        }
        XCTAssertTrue(extremeSummary.contains("omitted=\(Int.max)"), "Omitted count must saturate at Int.max")
        XCTAssertLessThanOrEqual(extremeSummary.utf8.count, 2048, "Must strictly respect 2048-byte limit for 8 worst-case records")

        let extremeInner = extremeSummary
            .dropFirst("[AGY-PORT-FAILURES] phase=readiness attempts=[".count)
            .dropLast("] omitted=\(Int.max)".count)
        let extremeRecords = extremeInner.split(separator: ";")
        XCTAssertEqual(extremeRecords.count, 8, "Must retain all 8 worst-case records")
        for (i, record) in extremeRecords.enumerated() {
            let expectedCode = (i % 2 == 0) ? Int.min : Int.max
            XCTAssertTrue(record.contains("port=\(65528 + i)"), "Port must be valid 5-digit port")
            XCTAssertTrue(record.contains("kind=unavailable.authorizationNeededNotAsked"))
            XCTAssertTrue(record.contains("url=\(expectedCode)"), "Must alternate Int.min and Int.max codes")
        }
    }

    func testSupervisorPerReadDiagnosticResetDoesNotLeakStaleFailures() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001, 50002]

        final class StateTrackingClient: AntigravityLoopbackClient, @unchecked Sendable {
            var readCount = 0
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken, onNetworkErrorCode: nil)
            }
            func retrieveUserQuotaSummary(
                port: Int,
                csrfToken: SecretString?,
                onNetworkErrorCode: (@Sendable (Int) -> Void)?
            ) async throws -> Data {
                if readCount == 0 {
                    // Read 1 (readiness): 50001 fails, 50002 succeeds
                    if port == 50001 {
                        throw ReadFailure.transport("readiness 50001 fail")
                    }
                    return validQuotaSummaryJSON()
                } else if readCount == 1 {
                    // Read 2 (warm): both ports succeed, tries 50001 first and succeeds immediately
                    return validQuotaSummaryJSON()
                } else {
                    // Read 3 (warm): 50001 fails, 50002 succeeds
                    if port == 50001 {
                        throw ReadFailure.transport("warm 50001 fail")
                    }
                    return validQuotaSummaryJSON()
                }
            }
        }

        let client = StateTrackingClient()
        final class SummaryRecorder: @unchecked Sendable {
            var summaries: [String] = []
            let lock = NSLock()
            func record(_ s: String) {
                lock.lock()
                defer { lock.unlock() }
                summaries.append(s)
            }
            func getSummaries() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return summaries
            }
        }
        let recorder = SummaryRecorder()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 2.0,
            onPortDiagnostic: { summary in recorder.record(summary) }
        )

        // Read 1 (Readiness probe with 1 candidate failure)
        let reading1 = try await supervisor.read()
        XCTAssertEqual(reading1.windows.count, 4)
        XCTAssertEqual(recorder.getSummaries().count, 1)
        XCTAssertEqual(
            recorder.getSummaries()[0],
            "[AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=transport,url=none,http=none] omitted=0"
        )

        // Read 2 (Warm read with 0 failures)
        client.readCount = 1
        let reading2 = try await supervisor.read()
        XCTAssertEqual(reading2.windows.count, 4)
        XCTAssertEqual(recorder.getSummaries().count, 1, "Successful read with 0 candidate failures must not emit diagnostic")

        // Read 3 (Warm read with 1 candidate failure)
        client.readCount = 2
        let reading3 = try await supervisor.read()
        XCTAssertEqual(reading3.windows.count, 4)
        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 2)
        XCTAssertEqual(
            summaries[1],
            "[AGY-PORT-FAILURES] phase=warm attempts=[port=50001,kind=transport,url=none,http=none] omitted=0",
            "Subsequent read must not leak or accumulate candidate failure attempts from earlier reads"
        )
    }

    func testWarmReadIsolatesDifferentURLCodesAcrossCandidatePorts() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001, 50002]

        final class DistinctCodeClient: AntigravityLoopbackClient, @unchecked Sendable {
            var isWarm = false
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken, onNetworkErrorCode: nil)
            }
            func retrieveUserQuotaSummary(
                port: Int,
                csrfToken: SecretString?,
                onNetworkErrorCode: (@Sendable (Int) -> Void)?
            ) async throws -> Data {
                if !isWarm {
                    // Readiness succeeds on port 50002
                    if port == 50001 {
                        throw ReadFailure.transport("initial 50001 fail")
                    }
                    return validQuotaSummaryJSON()
                }
                // Warm read: report distinct numeric codes
                if port == 50001 {
                    onNetworkErrorCode?(-1004) // CannotConnectToHost
                    throw ReadFailure.transport("cannot connect to 50001")
                } else {
                    onNetworkErrorCode?(-1001) // TimedOut
                    throw ReadFailure.transport("timed out on 50002")
                }
            }
        }

        let client = DistinctCodeClient()
        final class SummaryRecorder: @unchecked Sendable {
            var summaries: [String] = []
            let lock = NSLock()
            func record(_ s: String) {
                lock.lock()
                defer { lock.unlock() }
                summaries.append(s)
            }
            func getSummaries() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return summaries
            }
        }
        let recorder = SummaryRecorder()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 2.0,
            onPortDiagnostic: { summary in recorder.record(summary) }
        )

        // Read 1 (readiness)
        _ = try await supervisor.read()
        client.isWarm = true

        // Read 2 (warm read fails on all candidate ports)
        do {
            _ = try await supervisor.read()
            XCTFail("Expected warm read to throw when all ports fail")
        } catch let failure as ReadFailure {
            guard case .transport = failure else {
                XCTFail("Expected transport failure, got: \(failure)")
                return
            }
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 2)
        XCTAssertEqual(
            summaries[1],
            "[AGY-PORT-FAILURES] phase=warm attempts=[port=50001,kind=transport,url=-1004,http=none;port=50002,kind=transport,url=-1001,http=none] omitted=0",
            "URL numeric error codes must be strictly bound to their respective port attempt and never cross-contaminate"
        )
    }

    func testDiagnosticOmitsHostileErrorTextAndUserInfoFromSummaryAndLogSink() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LogSinkHostileTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let logURL = tempDir.appendingPathComponent("agent.log")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = TestWallClock()
        let sink = RuntimeLogSink(logFileURL: logURL, clock: clock)

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001]

        let hostileToken = "BEARER_SECRET_TOKEN_ABCD1234_NEVER_LEAK"

        final class HostileErrorClient: AntigravityLoopbackClient, @unchecked Sendable {
            let secret: String
            init(secret: String) { self.secret = secret }
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken, onNetworkErrorCode: nil)
            }
            func retrieveUserQuotaSummary(
                port: Int,
                csrfToken: SecretString?,
                onNetworkErrorCode: (@Sendable (Int) -> Void)?
            ) async throws -> Data {
                throw ReadFailure.transport("Failed with authorization header Bearer \(secret)")
            }
        }

        let client = HostileErrorClient(secret: hostileToken)
        final class SummaryRecorder: @unchecked Sendable {
            var summaries: [String] = []
            let lock = NSLock()
            func record(_ s: String) {
                lock.lock()
                defer { lock.unlock() }
                summaries.append(s)
            }
            func getSummaries() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return summaries
            }
        }
        let recorder = SummaryRecorder()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 0.1,
            onPortDiagnostic: { summary in
                recorder.record(summary)
                sink.logInfo(summary)
            }
        )

        do {
            _ = try await supervisor.read()
            XCTFail("Expected throw")
        } catch {}

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        guard let summary = summaries.first else {
            XCTFail("Expected summary")
            return
        }

        // Verify summary contains NO hostile tokens and matches exact grammar
        XCTAssertFalse(summary.contains(hostileToken), "Diagnostic summary must never contain error detail secrets")
        XCTAssertFalse(summary.contains("Bearer"), "Diagnostic summary must discard error descriptions")
        XCTAssertEqual(
            summary,
            "[AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=transport,url=none,http=none] omitted=0"
        )

        // Verify written log line on disk
        let logContent = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertFalse(logContent.contains(hostileToken), "Log file must never contain injected secret token")
        XCTAssertFalse(logContent.contains("Bearer"), "Log file must not contain hostile error text")
        XCTAssertTrue(
            logContent.contains("[INFO] [AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=transport,url=none,http=none] omitted=0")
        )
    }

    func testCallerCancellationFlushesEarlierFailuresWithoutManufacturingCancelledAttempt() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001, 50002]

        final class CancellationTestClient: AntigravityLoopbackClient, @unchecked Sendable {
            var onPort2: (@Sendable () -> Void)?
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken, onNetworkErrorCode: nil)
            }
            func retrieveUserQuotaSummary(
                port: Int,
                csrfToken: SecretString?,
                onNetworkErrorCode: (@Sendable (Int) -> Void)?
            ) async throws -> Data {
                if port == 50001 {
                    onNetworkErrorCode?(-1004)
                    throw ReadFailure.transport("Connection failed")
                }
                onPort2?()
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                throw CancellationError()
            }
        }

        let client = CancellationTestClient()
        final class SummaryRecorder: @unchecked Sendable {
            var summaries: [String] = []
            let lock = NSLock()
            func record(_ s: String) {
                lock.lock()
                defer { lock.unlock() }
                summaries.append(s)
            }
            func getSummaries() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return summaries
            }
        }
        let recorder = SummaryRecorder()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 2.0,
            onPortDiagnostic: { summary in recorder.record(summary) }
        )

        let task = Task {
            try await supervisor.read()
        }

        client.onPort2 = {
            task.cancel()
        }

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1, "Must flush earlier completed failures on cancellation")
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=transport,url=-1004,http=none] omitted=0"
        )
    }

    func testWarmReadWireFailureWithDeadChildThrowsProviderSpawnFailed() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        final class DyingWarmProcEnum: ProcessEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            var isAliveCalls = 0
            let handle: ProcessHandle

            init(handle: ProcessHandle) { self.handle = handle }

            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [handle] }

            func isAlive(_ process: ProcessHandle) throws -> Bool {
                lock.lock()
                defer { lock.unlock() }
                isAliveCalls += 1
                // Call 1: cold read readiness
                // Call 2: warm read pre-check -> return true
                // Call 3: warm read post-failure check -> return false (child died during on-wire request!)
                if isAliveCalls >= 3 {
                    return false
                }
                return true
            }

            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let procEnum = DyingWarmProcEnum(handle: handle)
        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001]

        final class WireFailClient: AntigravityLoopbackClient, @unchecked Sendable {
            var callCount = 0
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                callCount += 1
                if callCount == 1 {
                    return validQuotaSummaryJSON()
                }
                throw ReadFailure.transport("Connection reset by peer")
            }
        }

        let client = WireFailClient()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 2.0
        )

        // First read succeeds (spawns and becomes warm)
        _ = try await supervisor.read()

        // Second read: warm read executes, fails on wire, and post-wire liveness check reports child dead
        do {
            _ = try await supervisor.read()
            XCTFail("Expected throw on dead warm child")
        } catch let failure as ReadFailure {
            guard case .unavailable(.providerSpawnFailed(let detail)) = failure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(failure)")
            }
            XCTAssertTrue(detail.contains("warm child process died"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testWarmReadWireFailureWithInspectionFailureThrowsTransport() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        final class FlakyWarmProcEnum: ProcessEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            var isAliveCalls = 0
            let handle: ProcessHandle

            init(handle: ProcessHandle) { self.handle = handle }

            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [handle] }

            func isAlive(_ process: ProcessHandle) throws -> Bool {
                lock.lock()
                defer { lock.unlock() }
                isAliveCalls += 1
                // Call 1: cold read readiness
                // Call 2: warm read pre-check -> return true
                // Call 3: warm read post-failure check -> throw inspection error!
                if isAliveCalls == 3 {
                    throw ProcessInspectionError.enumerationFailed("libproc failed")
                }
                return true
            }

            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let procEnum = FlakyWarmProcEnum(handle: handle)
        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001]

        final class FailingWarmClient: AntigravityLoopbackClient, @unchecked Sendable {
            var callCount = 0
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                callCount += 1
                if callCount == 1 {
                    return validQuotaSummaryJSON()
                }
                throw ReadFailure.transport("HTTP 500 error on wire")
            }
        }

        let client = FailingWarmClient()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 2.0
        )

        // First read succeeds and warms child
        _ = try await supervisor.read()

        // Second read fails on wire, then inspection throws
        do {
            _ = try await supervisor.read()
            XCTFail("Expected throw on warm read inspection failure")
        } catch let failure as ReadFailure {
            guard case .transport(let msg) = failure else {
                return XCTFail("Expected .transport, got \(failure)")
            }
            XCTAssertTrue(msg.contains("Antigravity process inspection failed"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    /// A live child that fails a warm read is replaced, not reused.
    ///
    /// On 2026-09-15 Finch spawned its `agy` child four seconds after login, before Wi-Fi was up.
    /// The child failed its token load and answered HTTP 500 "You are not logged into Antigravity"
    /// to every read after that. `read` kept it because it was alive, and `resetIdleTimer()` ran on
    /// every five-minute retry, so the idle kill never fired. A child spawned by hand at 10:47
    /// answered 200 (`scratch/CLAUDE-DESKTOP-INSTALL-2026-09-14.md:71–85`).
    ///
    /// Three things must hold: the child is actually signalled, the supervisor forgets it, and the
    /// next read spawns. The thrown error is the wire error unchanged, so a failed read on a live
    /// child stays distinguishable from a child that died.
    func testWarmReadFailureOnLiveChildTerminatesItSoTheNextReadSpawns() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        /// Alive until SIGTERM, dead until the launcher runs again. The fake launcher hands back the
        /// same handle for both spawns, so the enumerator has to be told when the second child exists.
        final class AliveUntilSignalledThenRelaunchedEnum: ProcessEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            private var dead = false
            let handle: ProcessHandle
            init(handle: ProcessHandle) { self.handle = handle }
            func markSignalled() { lock.withLock { dead = true } }
            func markRelaunched() { lock.withLock { dead = false } }
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [handle] }
            func isAlive(_ process: ProcessHandle) throws -> Bool { lock.withLock { !dead } }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let procEnum = AliveUntilSignalledThenRelaunchedEnum(handle: handle)
        launcher.onLaunch = { procEnum.markRelaunched() }
        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001]

        /// Answers the first and third requests; fails the second the way the stuck child did.
        /// `withLock`, not `lock()`: the method is async and `NSLock.lock()` is unavailable there.
        final class FailsSecondRequestClient: AntigravityLoopbackClient, @unchecked Sendable {
            private let lock = NSLock()
            private var callCount = 0
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                let call = lock.withLock { () -> Int in
                    callCount += 1
                    return callCount
                }
                if call == 2 {
                    throw ReadFailure.transport("HTTP 500: You are not logged into Antigravity")
                }
                return validQuotaSummaryJSON()
            }
        }

        let signalCollector = SignalCollector()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: FailsSecondRequestClient(),
            readinessTimeout: 2.0,
            shutdownTimeout: 0.05,
            signalSender: { pid, sig in
                signalCollector.record(pid: pid, signal: sig)
                procEnum.markSignalled()
                return 0
            }
        )

        // First read spawns and warms the child.
        _ = try await supervisor.read()
        XCTAssertEqual(launcher.launchCount, 1)

        // Second read fails on the wire with the child still alive.
        do {
            _ = try await supervisor.read()
            XCTFail("Expected the warm read to throw")
        } catch let failure as ReadFailure {
            XCTAssertEqual(
                failure, .transport("HTTP 500: You are not logged into Antigravity"),
                "the wire error must be thrown exactly as it was, not reclassified as a death"
            )
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(
            signalCollector.recorded.filter { $0.0 == handle.pid && $0.1 == SIGTERM }.count, 1,
            "the live child must actually be signalled; forgetting it without a signal leaves it running"
        )
        XCTAssertNil(supervisor.getActiveChild(), "a child that failed a warm read must not be kept for the next one")

        // Third read spawns a fresh child instead of reusing the one that failed.
        _ = try await supervisor.read()
        XCTAssertEqual(launcher.launchCount, 2, "the next read must spawn, not reuse the failed child")
    }

    /// Port discovery failing is a host-side inspection problem, not evidence against the child,
    /// and must not cost it. The `isAlive` checks either side of the warm read already retain the
    /// child when they fail; this keeps the port scan on the same footing. Found by Codex reviewing
    /// the v1 plan on 2026-09-15: with the scan inside `performWarmRead`, its failure reached the
    /// catch that terminates and a healthy, authenticated child was killed for a `proc_pidinfo`
    /// error that never touched it.
    func testWarmPortScanFailureRetainsTheLiveChild() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.aliveMap[handle] = true

        /// Scans once, throws once, scans again: the second read's scan is the one that fails.
        final class ThrowsOnSecondScanPortEnum: ListeningPortEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            private var scans = 0
            let ports: [Int]
            init(ports: [Int]) { self.ports = ports }
            func listeningTCPPorts(for process: ProcessHandle) throws -> [Int] {
                let scan = lock.withLock { () -> Int in
                    scans += 1
                    return scans
                }
                if scan == 2 {
                    throw ProcessInspectionError.enumerationFailed("proc_pidinfo failed")
                }
                return ports
            }
        }
        let portEnum = ThrowsOnSecondScanPortEnum(ports: [50001])
        let client = FakeLoopbackClient()
        client.quotaResult = .success(validQuotaSummaryJSON())

        let signalCollector = SignalCollector()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 2.0,
            signalSender: { pid, sig in
                signalCollector.record(pid: pid, signal: sig)
                return 0
            }
        )

        _ = try await supervisor.read()
        XCTAssertEqual(launcher.launchCount, 1)

        do {
            _ = try await supervisor.read()
            XCTFail("Expected the port scan failure to throw")
        } catch let failure as ReadFailure {
            guard case .transport(let message) = failure else {
                return XCTFail("Expected .transport, got \(failure)")
            }
            XCTAssertTrue(message.contains("Antigravity process inspection failed"), message)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(signalCollector.recorded.isEmpty, "an inspection failure must not signal the child")
        XCTAssertNotNil(supervisor.getActiveChild(), "an inspection failure must not forget the child")

        _ = try await supervisor.read()
        XCTAssertEqual(launcher.launchCount, 1, "the third read must reuse the child, not spawn")
    }

    /// A kill that fails keeps the ownership record: it is the only durable identity of a child that
    /// may still be running. Before this, the next spawn's save overwrote that record and the child
    /// became an orphan nothing could find. The path existed via the idle timer; Task 1 made it
    /// reachable from every failed poll (Codex, plan review 2026-09-15, P1). Now the spawn is
    /// refused, with the pid in the error, until the recorded child is established dead — and then
    /// goes ahead and reaps the record exactly once.
    ///
    /// The fake launcher hands back the same handle for both spawns, so the two records compare
    /// equal; the proof of the relaunch is `launchCount` and `deleteCount`, not record inequality.
    func testSpawnIsRefusedWhileARecordedChildIsNotEstablishedDead() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        /// Ignores every signal until `release()`. Alive again after a relaunch, because the fake
        /// launcher hands back the same handle for the second child.
        final class UnkillableUntilReleasedEnum: ProcessEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            private var dead = false
            let handle: ProcessHandle
            init(handle: ProcessHandle) { self.handle = handle }
            func release() { lock.withLock { dead = true } }
            func markRelaunched() { lock.withLock { dead = false } }
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [handle] }
            func isAlive(_ process: ProcessHandle) throws -> Bool { lock.withLock { !dead } }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }
        let procEnum = UnkillableUntilReleasedEnum(handle: handle)
        launcher.onLaunch = { procEnum.markRelaunched() }
        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001]

        /// Answers the first and third requests; fails the second.
        final class FailsSecondRequestClient: AntigravityLoopbackClient, @unchecked Sendable {
            private let lock = NSLock()
            private var callCount = 0
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                let call = lock.withLock { () -> Int in
                    callCount += 1
                    return callCount
                }
                if call == 2 {
                    throw ReadFailure.transport("HTTP 500: You are not logged into Antigravity")
                }
                return validQuotaSummaryJSON()
            }
        }

        let reports = ReportCollector()
        let signalCollector = SignalCollector()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: FailsSecondRequestClient(),
            readinessTimeout: 2.0,
            shutdownTimeout: 0.05,
            signalSender: { pid, sig in
                signalCollector.record(pid: pid, signal: sig)
                return 0
            },
            onCleanupFailure: { reports.record($0) }
        )

        _ = try await supervisor.read()
        let firstRecord = try XCTUnwrap(store.savedRecord)

        // Warm failure on a child that survives SIGTERM and SIGKILL: the kill fails, the record stays,
        // the read's own cause is still what is thrown.
        do {
            _ = try await supervisor.read()
            XCTFail("Expected the warm read to throw")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .transport("HTTP 500: You are not logged into Antigravity"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(signalCollector.recorded.map { $0.1 }, [SIGTERM, SIGKILL])
        XCTAssertEqual(store.savedRecord, firstRecord, "a failed kill must keep the record")
        XCTAssertEqual(reports.messages.filter { $0.contains("failed to terminate after SIGKILL") }.count, 1)
        XCTAssertNil(supervisor.getActiveChild())

        // Next read: the spawn is refused, the record is untouched, no second child is launched.
        do {
            _ = try await supervisor.read()
            XCTFail("Expected the spawn to be refused")
        } catch let failure as ReadFailure {
            guard case .unavailable(.providerSpawnFailed(let detail)) = failure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(failure)")
            }
            XCTAssertTrue(detail.contains("spawn refused"), detail)
            XCTAssertTrue(detail.contains("pid \(handle.pid)"), detail)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(launcher.launchCount, 1, "no second child may be launched over a live recorded one")
        XCTAssertEqual(store.savedRecord, firstRecord, "the refused spawn must not touch the record")

        // The old child finally dies: the record is reaped and the spawn goes ahead.
        procEnum.release()
        _ = try await supervisor.read()
        XCTAssertEqual(launcher.launchCount, 2)
        XCTAssertEqual(store.deleteCount, 1, "the stale record is deleted exactly once, by the reap")
        XCTAssertNotNil(store.savedRecord)
    }

    /// A scan that fails because the child died between the liveness check and the scan keeps the
    /// classification it always had — cleanup and "warm child process died" — rather than the
    /// inspection-failure text Task 2 gave every scan failure. The difference matters twice: an
    /// `.unavailable` retries at normal cadence while a `.transport` earns the 300 s backoff, and a
    /// dead child left as `activeChild` is one more read away from being replaced. Found by Codex
    /// reviewing the diff on 2026-09-15; `testWarmPortScanFailureRetainsTheLiveChild` holds liveness
    /// true throughout and could not see it.
    func testWarmScanFailureOnADeadChildIsStillReportedAsDeath() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        /// Alive for the cold readiness check and the warm precheck, dead from the recheck on.
        final class DiesBeforeTheScanProcEnum: ProcessEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            private var isAliveCalls = 0
            let handle: ProcessHandle
            init(handle: ProcessHandle) { self.handle = handle }
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [handle] }
            func isAlive(_ process: ProcessHandle) throws -> Bool {
                let call = lock.withLock { () -> Int in
                    isAliveCalls += 1
                    return isAliveCalls
                }
                // Call 1: cold readiness. Call 2: warm precheck. Call 3 onwards: the recheck after
                // the failed scan, then terminateProcess's own guard.
                return call < 3
            }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        /// Scans once for readiness, then throws what the Darwin enumerator throws once the process
        /// is gone.
        final class ProcessGoneOnSecondScanPortEnum: ListeningPortEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            private var scans = 0
            func listeningTCPPorts(for process: ProcessHandle) throws -> [Int] {
                let scan = lock.withLock { () -> Int in
                    scans += 1
                    return scans
                }
                if scan >= 2 {
                    throw ProcessInspectionError.processGone
                }
                return [50001]
            }
        }

        let client = FakeLoopbackClient()
        client.quotaResult = .success(validQuotaSummaryJSON())
        let signalCollector = SignalCollector()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: DiesBeforeTheScanProcEnum(handle: handle),
            portEnumerator: ProcessGoneOnSecondScanPortEnum(),
            loopbackClient: client,
            readinessTimeout: 2.0,
            signalSender: { pid, sig in
                signalCollector.record(pid: pid, signal: sig)
                return 0
            }
        )

        _ = try await supervisor.read()
        XCTAssertEqual(launcher.launchCount, 1)

        do {
            _ = try await supervisor.read()
            XCTFail("Expected the dead child to be reported")
        } catch let failure as ReadFailure {
            XCTAssertEqual(
                failure,
                .unavailable(.providerSpawnFailed("Antigravity spawn failed: warm child process died")),
                "a child that died before the scan keeps the classification it had before Task 2"
            )
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertNil(supervisor.getActiveChild(), "a dead child must not be kept as the warm child")
        XCTAssertTrue(signalCollector.recorded.isEmpty, "a child already dead is not signalled")
        XCTAssertNil(store.savedRecord, "death established, so the record is deleted")
    }

    /// The reap in `spawnAndPublishChild` is an `await` that can run for seconds, and neither
    /// cancellation nor `shutdown()` aborts it: the termination sleeps use `try?`. The cancellation
    /// and shutdown checks sat above that await, so a read cancelled mid-reap still launched a
    /// child that the post-launch guard then had to kill — and if that kill failed, the child had
    /// no record. Found by Codex reviewing the diff on 2026-09-15. Both are now rechecked after
    /// the reap.
    ///
    /// The cancel comes from inside the reap's own termination poll, on the read's task, so there
    /// is no race between the test and the read.
    func testReadCancelledDuringTheReapDoesNotLaunch() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        /// Ignores every signal until `release()`.
        final class UnkillableUntilReleasedEnum: ProcessEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            private var dead = false
            let handle: ProcessHandle
            init(handle: ProcessHandle) { self.handle = handle }
            func release() { lock.withLock { dead = true } }
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [handle] }
            func isAlive(_ process: ProcessHandle) throws -> Bool { lock.withLock { !dead } }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }
        let procEnum = UnkillableUntilReleasedEnum(handle: handle)
        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001]

        /// Answers the first request; fails the second.
        final class FailsSecondRequestClient: AntigravityLoopbackClient, @unchecked Sendable {
            private let lock = NSLock()
            private var callCount = 0
            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }
            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                let call = lock.withLock { () -> Int in
                    callCount += 1
                    return callCount
                }
                if call == 2 {
                    throw ReadFailure.transport("HTTP 500: You are not logged into Antigravity")
                }
                return validQuotaSummaryJSON()
            }
        }

        /// Long sleeps (the idle timer, the readiness deadline) are real. Short ones — the
        /// termination polls — return at once; the first short sleep after `arm()` also cancels
        /// the task it is called on and lets the old child die, which is the moment under test.
        final class CancelsReadOnArmedTerminationPoll: Sleeper, @unchecked Sendable {
            private let lock = NSLock()
            private var armed = false
            private var fired = false
            let onFire: @Sendable () -> Void
            init(onFire: @escaping @Sendable () -> Void) { self.onFire = onFire }
            func arm() { lock.withLock { armed = true } }
            func sleep(for duration: Duration) async throws {
                guard duration < .seconds(1) else {
                    try await Task.sleep(for: duration)
                    return
                }
                let fireNow = lock.withLock { () -> Bool in
                    guard armed, !fired else { return false }
                    fired = true
                    return true
                }
                if fireNow {
                    withUnsafeCurrentTask { $0?.cancel() }
                    onFire()
                }
            }
        }
        let sleeper = CancelsReadOnArmedTerminationPoll(onFire: { procEnum.release() })

        let reports = ReportCollector()
        let signalCollector = SignalCollector()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: FailsSecondRequestClient(),
            sleeper: sleeper,
            readinessTimeout: 2.0,
            shutdownTimeout: 0.05,
            signalSender: { pid, sig in
                signalCollector.record(pid: pid, signal: sig)
                return 0
            },
            onCleanupFailure: { reports.record($0) }
        )

        // Spawn, then fail a warm read on a child that ignores signals: the record is kept.
        _ = try await supervisor.read()
        do {
            _ = try await supervisor.read()
            XCTFail("Expected the warm read to throw")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .transport("HTTP 500: You are not logged into Antigravity"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertNotNil(store.savedRecord, "a failed kill must keep the record")
        XCTAssertEqual(launcher.launchCount, 1)
        XCTAssertNil(supervisor.getActiveChild())

        // Next read reaps. Mid-reap the read is cancelled and the old child dies, so the reap
        // succeeds — and then the spawn must stop, not launch.
        sleeper.arm()
        let readTask = Task {
            try await supervisor.read()
        }
        do {
            _ = try await readTask.value
            XCTFail("Expected the cancelled read to throw")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertEqual(launcher.launchCount, 1, "a read cancelled during the reap must not launch a replacement")
        XCTAssertEqual(store.deleteCount, 1, "the old child died during the reap, so its record was reaped")
        XCTAssertNil(store.savedRecord)
        XCTAssertNil(supervisor.getActiveChild())
    }

    /// The post-save cancellation branch is the only cleanup path where an ownership record already
    /// exists, and deleting it after a *failed* cleanup destroys the sole durable
    /// `(pid, startTimeMicros, executablePath)` identity for a child that may still be running —
    /// leaving nothing for a later startup reap to find.
    ///
    /// The Lead introduced exactly that regression on 2026-09-03 by moving the delete after a helper
    /// that returns cleanup failures instead of throwing them, so the delete ran unconditionally.
    /// Codex caught it. This holds the fix: deletion is now conditional on death being established.
    func testFailedCleanupAfterSaveKeepsTheOwnershipRecord() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: 9999, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        struct InspectionBroken: Error {}

        /// Alive while the child is launched and discovered, then inspection breaks, so the
        /// termination inside cleanup throws and death is never established.
        final class InspectionBreaksAfterLaunchEnum: ProcessEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            let handle: ProcessHandle
            init(handle: ProcessHandle) { self.handle = handle }
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [handle] }
            func isAlive(_ process: ProcessHandle) throws -> Bool {
                lock.lock(); defer { lock.unlock() }
                calls += 1
                if calls == 1 { return true }
                throw InspectionBroken()
            }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let signalCollector = SignalCollector()
        let taskBox = SupervisorTaskBox()
        store.onSave = {
            taskBox.cancel()
        }

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: InspectionBreaksAfterLaunchEnum(handle: handle),
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            shutdownTimeout: 0.05,
            signalSender: { pid, sig in
                signalCollector.record(pid: pid, signal: sig)
                return 0
            }
        )

        let readTask = Task {
            try await supervisor.read()
        }
        taskBox.set(readTask)

        do {
            _ = try await readTask.value
            XCTFail("read() must throw when cleanup fails")
        } catch let failure as ReadFailure {
            guard case .transport(let msg) = failure else {
                return XCTFail("Expected .transport, got \(failure)")
            }
            XCTAssertTrue(msg.contains("cleanup failed") && msg.contains("process inspection failed"), "Expected cleanup failure message: \(msg)")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(store.deleteCount, 0, "ownership record must NOT be deleted when cleanup failed")
        XCTAssertNotNil(store.load(), "failed cleanup must preserve the only durable identity for a possibly-live child")
        XCTAssertTrue(signalCollector.recorded.contains { $0.0 == 9999 && $0.1 == SIGTERM }, "signal path must have run")
    }

    /// Companion to testFailedCleanupAfterSaveKeepsTheOwnershipRecord: proves that when cleanup
    /// succeeds after post-save cancellation, the record is deleted by THIS caller.
    func testSuccessfulCleanupAfterSaveDeletesTheOwnershipRecord() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: 9999, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let signalCollector = SignalCollector()
        let taskBox = SupervisorTaskBox()
        store.onSave = {
            taskBox.cancel()
        }

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            shutdownTimeout: 0.05,
            signalSender: { pid, sig in
                signalCollector.record(pid: pid, signal: sig)
                procEnum.aliveMap[handle] = false
                return 0
            }
        )

        let readTask = Task {
            try await supervisor.read()
        }
        taskBox.set(readTask)

        do {
            _ = try await readTask.value
            XCTFail("read() must throw CancellationError when cancelled post-save")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertEqual(store.deleteCount, 1, "record must be deleted by this caller upon established death")
        XCTAssertNil(store.load(), "record must be deleted")
        XCTAssertTrue(signalCollector.recorded.contains { $0.0 == 9999 && $0.1 == SIGTERM }, "signal path must have run")
    }

    func testConcurrentShutdownBetweenLaunchAndSaveTerminatesChildAndPreventsOrphan() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: 9999, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        let client = FakeLoopbackClient()

        let signalCollector = SignalCollector()

        let box = SupervisorBox()
        let shutdownCompleted = expectation(description: "shutdown completed")

        store.onSave = {
            Task {
                await box.value?.shutdown()
                shutdownCompleted.fulfill()
            }
            // Sleep briefly to ensure shutdown() sets isShuttingDown = true and starts awaiting lifecycleLock
            usleep(50_000)
        }

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            shutdownTimeout: 0.05,
            signalSender: { pid, sig in
                signalCollector.record(pid: pid, signal: sig)
                procEnum.aliveMap[handle] = false
                return 0
            }
        )
        box.value = supervisor

        do {
            _ = try await supervisor.read()
            XCTFail("read() must throw CancellationError when racing shutdown")
        } catch is CancellationError {
            // Expected: racing shutdown aborted the launch
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        // Must be deleted immediately by read()'s post-save handler, before queued shutdown runs
        XCTAssertEqual(store.deleteCount, 1, "record must be deleted by read()'s post-save handler before queued shutdown runs")

        await fulfillment(of: [shutdownCompleted], timeout: 5.0)

        // Child process MUST have received a termination signal (SIGTERM)
        let hadSigterm = signalCollector.recorded.contains { $0.0 == 9999 && $0.1 == SIGTERM }
        XCTAssertTrue(hadSigterm, "Launched child must be terminated when shutdown races launch")

        // No active child must remain recorded
        XCTAssertNil(store.load(), "Ownership record must not persist after shutdown")
    }

    func testSaveThrowsAfterWritingDeletesRecordWhenCleanupSucceeds() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        store.failSaveAfterWriting = true
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: 9999, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let signalCollector = SignalCollector()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            shutdownTimeout: 0.05,
            signalSender: { pid, sig in
                signalCollector.record(pid: pid, signal: sig)
                procEnum.aliveMap[handle] = false
                return 0
            }
        )

        do {
            _ = try await supervisor.read()
            XCTFail("read() must throw when save throws")
        } catch let failure as ReadFailure {
            guard case .unavailable(.providerSpawnFailed(let msg)) = failure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(failure)")
            }
            XCTAssertTrue(msg.contains("ownership record save failed"), "Error must name save failure: \(msg)")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(store.deleteCount, 1, "partially-written record must be deleted when cleanup succeeds")
        XCTAssertNil(store.load(), "record must not persist")
        XCTAssertTrue(signalCollector.recorded.contains { $0.0 == 9999 && $0.1 == SIGTERM }, "signal path must have run")
    }

    func testSaveThrowsAfterWritingKeepsRecordWhenCleanupFails() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        store.failSaveAfterWriting = true
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: 9999, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        struct InspectionBroken: Error {}
        final class InspectionFailsOnAliveEnum: ProcessEnumerator, @unchecked Sendable {
            let handle: ProcessHandle
            init(handle: ProcessHandle) { self.handle = handle }
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [handle] }
            func isAlive(_ process: ProcessHandle) throws -> Bool { throw InspectionBroken() }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: InspectionFailsOnAliveEnum(handle: handle),
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            shutdownTimeout: 0.05,
            signalSender: { _, _ in 0 }
        )

        do {
            _ = try await supervisor.read()
            XCTFail("read() must throw when save throws")
        } catch let failure as ReadFailure {
            guard case .unavailable(.providerSpawnFailed(let msg)) = failure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(failure)")
            }
            XCTAssertTrue(msg.contains("ownership record save failed"), "Error must name save failure: \(msg)")
            XCTAssertTrue(msg.contains("cleanup failed"), "Error must name cleanup failure: \(msg)")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(store.deleteCount, 0, "record must NOT be deleted when cleanup failed")
        XCTAssertNotNil(store.load(), "record must be preserved for startup reap")
    }

    func testChildProcessDiedBeforeReadinessDeadline() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: 8888, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        final class DiesPostDeadlineEnum: ProcessEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            private var isAliveCalls = 0
            let handle: ProcessHandle
            init(handle: ProcessHandle) { self.handle = handle }
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [handle] }
            func isAlive(_ process: ProcessHandle) throws -> Bool {
                lock.lock()
                defer { lock.unlock() }
                isAliveCalls += 1
                return isAliveCalls <= 1
            }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: DiesPostDeadlineEnum(handle: handle),
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            readinessTimeout: 0.05,
            shutdownTimeout: 0.05,
            signalSender: { _, _ in 0 }
        )

        do {
            _ = try await supervisor.read()
            XCTFail("Expected read to fail when child died before readiness deadline")
        } catch let failure as ReadFailure {
            guard case .unavailable(.providerSpawnFailed(let detail)) = failure else {
                return XCTFail("Expected .unavailable(.providerSpawnFailed), got \(failure)")
            }
            XCTAssertTrue(
                detail.contains("died before readiness deadline"),
                "must not collapse into 'during readiness probe' or a generic failure: \(detail)"
            )
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testStartupReapReportsUnrecordedProcessesWhenOwnershipRecordMissing() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        store.savedRecord = nil
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let unrecordedHandle = ProcessHandle(pid: 7777, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [unrecordedHandle]

        let messageCollector = MessageCollector()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            onUnrecordedProcess: { msg in
                messageCollector.record(msg)
            }
        )

        try await supervisor.performStartupReapIfNeeded()

        let hasReport = messageCollector.recorded.contains { $0.contains("unrecorded process(es) detected at startup without ownership record: PID(s) 7777") }
        XCTAssertTrue(hasReport, "unrecorded running agy processes must be reported to onUnrecordedProcess")
    }

    /// P1-b: Proves that process inspection failure during startup reap when no ownership record exists
    /// throws .transport and preserves retryability (does not set hasPerformedStartupReap = true).
    func testStartupReapThrowsAndRemainsRetryableWhenProcessInspectionFailsWithoutRecord() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        store.savedRecord = nil
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let unrecordedHandle = ProcessHandle(pid: 7777, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)

        struct InspectionBroken: Error {}
        final class ThrowingThenWorkingProcEnum: ProcessEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            private var shouldThrow = true
            let handle: ProcessHandle
            init(handle: ProcessHandle) { self.handle = handle }

            func setThrowing(_ throwing: Bool) {
                lock.lock()
                defer { lock.unlock() }
                shouldThrow = throwing
            }

            func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
                lock.lock()
                defer { lock.unlock() }
                if shouldThrow { throw InspectionBroken() }
                return [handle]
            }
            func isAlive(_ process: ProcessHandle) throws -> Bool { false }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let procEnum = ThrowingThenWorkingProcEnum(handle: unrecordedHandle)
        let messageCollector = MessageCollector()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            onUnrecordedProcess: { msg in
                messageCollector.record(msg)
            }
        )

        // Attempt 1: Enumeration fails. Must throw .transport and NOT mark startup reap complete.
        do {
            try await supervisor.performStartupReapIfNeeded()
            XCTFail("Must throw .transport on process inspection failure")
        } catch let failure as ReadFailure {
            guard case .transport(let msg) = failure else {
                return XCTFail("Expected .transport, got \(failure)")
            }
            XCTAssertTrue(msg.contains("process inspection failed"), "Must identify inspection failure: \(msg)")
        } catch {
            XCTFail("Expected ReadFailure.transport, got \(error)")
        }

        XCTAssertTrue(messageCollector.recorded.isEmpty, "no report emitted on inspection failure")

        // Attempt 2: Enumeration works now. Proves retryability was preserved.
        procEnum.setThrowing(false)

        try await supervisor.performStartupReapIfNeeded()
        let hasReport = messageCollector.recorded.contains { $0.contains("unrecorded process(es) detected at startup without ownership record: PID(s) 7777") }
        XCTAssertTrue(hasReport, "subsequent retry must succeed and report unrecorded processes")
    }

    /// P1-b: Proves that binary resolution failure during startup reap when no ownership record exists
    /// throws and preserves retryability (does not set hasPerformedStartupReap = true).
    func testStartupReapThrowsAndRemainsRetryableWhenResolverFailsWithoutRecord() async throws {
        let missingURL = tempDir.appendingPathComponent("nonexistent-agy")
        let missingResolver = AgyBinaryResolver(injectedExecutablePath: missingURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        store.savedRecord = nil
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let unrecordedHandle = ProcessHandle(pid: 7777, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [unrecordedHandle]
        let messageCollector = MessageCollector()

        let failingSupervisor = AgyChildSupervisor(
            resolver: missingResolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            onUnrecordedProcess: { msg in
                messageCollector.record(msg)
            }
        )

        // Attempt 1: Resolution fails. Must throw .providerBinaryMissing.
        do {
            try await failingSupervisor.performStartupReapIfNeeded()
            XCTFail("Must throw on resolver failure")
        } catch let failure as ReadFailure {
            guard case .unavailable(.providerBinaryMissing) = failure else {
                return XCTFail("Expected .unavailable(.providerBinaryMissing), got \(failure)")
            }
        } catch {
            XCTFail("Expected .providerBinaryMissing, got \(error)")
        }

        XCTAssertTrue(messageCollector.recorded.isEmpty, "no report emitted on resolver failure")
    }

    /// P1-a: Proves that publishing, draining, and terminating a child does not double-close
    /// the master PTY or close an unrelated descriptor reallocated into that descriptor number.
    func testSupervisorPublishedPathDoesNotDoubleCloseDescriptorAcrossDrainAndShutdown() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: 8888, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [4000]
        let loopback = FakeLoopbackClient()
        loopback.quotaResult = .success(validQuotaSummaryJSON())

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: loopback,
            shutdownTimeout: 0.1,
            signalSender: { pid, sig in
                procEnum.aliveMap[handle] = false
                return 0
            }
        )

        // Publish child via read()
        _ = try await supervisor.read()
        XCTAssertEqual(supervisor.getActiveChild()?.pid, 8888)
        guard let masterFD = launcher.lastMasterFD else {
            return XCTFail("launcher must record lastMasterFD")
        }

        // Terminate child and verify descriptor is closed through owner
        await supervisor.terminateActiveChild()
        XCTAssertNil(supervisor.getActiveChild())

        // Reallocate into the freed slot. POSIX open() returns lowest available descriptor number.
        let replacementFD = open("/dev/null", O_RDONLY)
        guard replacementFD >= 0 else {
            return XCTFail("Failed to allocate replacement descriptor")
        }
        defer { close(replacementFD) }
        XCTAssertEqual(replacementFD, masterFD, "replacement descriptor must occupy the freed descriptor slot")

        // Shutdown supervisor to trigger any remaining task/deinit cleanup
        await supervisor.shutdown()

        // Verify replacement descriptor remains open (not closed by a stale deinit or detached task double-close)
        var statBuf = stat()
        let fstatResult = fstat(replacementFD, &statBuf)
        XCTAssertEqual(fstatResult, 0, "replacement descriptor must remain open; supervisor published path must not double-close (errno: \(errno))")
    }

    func testTerminateProcessRechecksIdentityBeforeSigkillAndAvoidsSignallingRecycledPID() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: 9999, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        final class RecycledPIDProcEnum: ProcessEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            var isAliveCallCount = 0
            let handle: ProcessHandle

            init(handle: ProcessHandle) { self.handle = handle }

            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [handle] }

            func isAlive(_ process: ProcessHandle) throws -> Bool {
                lock.lock()
                defer { lock.unlock() }
                isAliveCallCount += 1
                // 1: initial SIGTERM check -> alive
                // 2+: deadline wait loop -> alive (simulate child didn't exit during SIGTERM wait)
                // When rechecked immediately before SIGKILL -> false (simulate process died & PID recycled)
                if isAliveCallCount >= 3 {
                    return false
                }
                return true
            }

            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let procEnum = RecycledPIDProcEnum(handle: handle)
        let portEnum = SupervisorFakeListeningPortEnumerator()
        let client = FakeLoopbackClient()

        let signalCollector = SignalCollector()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            shutdownTimeout: 0.1,
            signalSender: { pid, sig in
                signalCollector.record(pid: pid, signal: sig)
                return 0
            }
        )

        try await supervisor.terminateProcess(handle: handle)

        let sigterms = signalCollector.recorded.filter { $0.1 == SIGTERM }
        let sigkills = signalCollector.recorded.filter { $0.1 == SIGKILL }

        XCTAssertEqual(sigterms.count, 1, "Initial SIGTERM must be issued")
        XCTAssertEqual(sigkills.count, 0, "SIGKILL must NEVER be issued if process died and identity is gone before SIGKILL")
    }

    // The three tests below were added by the Lead at gate time on 2026-09-03. Mutation testing of
    // `terminateProcess` found that of its four guards, only the pre-SIGKILL identity check was
    // covered: removing the pre-SIGTERM identity guard, the SIGTERM errno check, or the post-SIGKILL
    // death confirmation each left the full 698-test suite green. The code was correct in all three
    // places; nothing held it correct.

    /// Removing the identity guard before SIGTERM left the suite green, so this covers the same
    /// property the recycled-PID test covers for SIGKILL: a handle that is not alive must never be
    /// signalled at all.
    func testTerminateProcessSendsNoSignalWhenChildIsAlreadyGoneBeforeSigterm() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: 9999, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = false // the child exited before termination began

        let signalCollector = SignalCollector()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            shutdownTimeout: 0.05,
            signalSender: { pid, sig in
                signalCollector.record(pid: pid, signal: sig)
                return 0
            }
        )

        try await supervisor.terminateProcess(handle: handle)

        XCTAssertEqual(
            signalCollector.recorded.count, 0,
            "No signal may be sent once the owned child is gone — the PID may belong to someone else"
        )
    }

    /// Removing the SIGTERM errno check left the suite green. A non-ESRCH SIGTERM failure means the
    /// child was not signalled, so it must surface rather than be followed by a wait for a death
    /// that cannot happen.
    func testTerminateProcessThrowsTransportWhenSigtermFailsWithNonESRCH() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: 9999, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            shutdownTimeout: 0.05,
            signalSender: { _, sig in sig == SIGTERM ? -1 : 0 },
            errnoProvider: { EPERM }
        )

        do {
            try await supervisor.terminateProcess(handle: handle)
            XCTFail("Expected terminateProcess to throw when SIGTERM returns a non-ESRCH error")
        } catch let failure as ReadFailure {
            guard case .transport(let msg) = failure else {
                return XCTFail("Expected .transport, got \(failure)")
            }
            XCTAssertTrue(
                msg.contains("SIGTERM failed with errno 1"),
                "The message must name SIGTERM and the errno, not collapse into a generic failure: \(msg)"
            )
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    /// Removing the post-SIGKILL death confirmation left the suite green, which would let
    /// termination report success while the child was still running. That is how nine orphaned agy
    /// processes survived unnoticed for 26 hours on 2026-09-02.
    func testTerminateProcessThrowsWhenChildSurvivesSigkill() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: 9999, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true // survives SIGTERM and SIGKILL alike

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            shutdownTimeout: 0.05,
            signalSender: { _, _ in 0 } // both signals report success
        )

        do {
            try await supervisor.terminateProcess(handle: handle)
            XCTFail("Expected terminateProcess to throw when the child outlives SIGKILL")
        } catch let failure as ReadFailure {
            guard case .transport(let msg) = failure else {
                return XCTFail("Expected .transport, got \(failure)")
            }
            XCTAssertTrue(msg.contains("failed to terminate after SIGKILL"), "Got: \(msg)")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    /// A child that is still being torn down 50 ms after SIGKILL is not a child that survived it.
    /// On 2026-09-18 two dark-wake reads reported "failed to terminate after SIGKILL" for children
    /// that were gone within minutes (pids 4533 and 7244, agent.log 03:33:40Z and 05:50:44Z); the
    /// single early sample was the defect, and the report told Mark a child "may still be running".
    func testTerminateProcessReturnsWhenChildDiesWithinTheSigkillWait() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: 9999, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]

        let clock = TestWallClock()
        procEnum.aliveSequence = [true, true, true, true, true, false]
        // 1: before SIGTERM
        // 2, 3: SIGTERM poll — the sleeper advances the clock 1.1 s per call, so the 2 s deadline
        //       passes after the second sample
        // 4: before SIGKILL
        // 5: first sample after SIGKILL — still alive; this is the sample the unedited code
        //    turns into "failed to terminate"
        // 6: second sample after SIGKILL — dead
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            wallClock: clock,
            sleeper: PollingAdvanceSleeper(clock: clock), // `:1024`, same class, advances 1.1 s per sub-second sleep
            shutdownTimeout: 2.0,
            signalSender: { _, _ in 0 }
        )
        try await supervisor.terminateProcess(handle: handle) // must not throw
        XCTAssertEqual(procEnum.aliveSequence, [], "every sample must have been consumed: the poll ran to the dead answer")
    }


    func testTerminateProcessThrowsTransportWhenSigkillFailsWithNonESRCH() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: 9999, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true // remains alive throughout

        let portEnum = SupervisorFakeListeningPortEnumerator()
        let client = FakeLoopbackClient()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            shutdownTimeout: 0.05,
            signalSender: { pid, sig in
                if sig == SIGKILL {
                    return -1 // simulate kill failure
                }
                return 0
            },
            errnoProvider: {
                EPERM // 1
            }
        )

        do {
            try await supervisor.terminateProcess(handle: handle)
            XCTFail("Expected terminateProcess to throw when SIGKILL returns non-ESRCH error")
        } catch let failure as ReadFailure {
            guard case .transport(let msg) = failure else {
                return XCTFail("Expected .transport, got \(failure)")
            }
            XCTAssertTrue(msg.contains("SIGKILL failed with errno 1"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testShutdownStateRefusesSpawn() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let procEnum = SupervisorFakeProcessEnumerator()
        let portEnum = SupervisorFakeListeningPortEnumerator()
        let client = FakeLoopbackClient()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        // Explicit shutdown initiates shutting down state
        await supervisor.shutdown()

        do {
            _ = try await supervisor.read()
            XCTFail("Expected read to be refused after shutdown")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertEqual(launcher.launchCount, 0, "No process should be launched after shutdown")
    }

    /// R2: Proves that AgyChildSupervisor reports closeMaster() failure through onCleanupFailure on shutdown.
    func testSupervisorReportsCloseMasterFailureViaOnCleanupFailure() async throws {
        let handle = ProcessHandle(pid: 9991, startTime: Date(), startTimeMicros: 1000, executablePath: binaryURL.path)
        let isClosing = SupervisorDrainFlag()
        let child = AgyLaunchedChild(
            handle: handle,
            masterFD: 55,
            readFn: { _, _, _ in
                if Task.isCancelled {
                    return 0
                }
                usleep(20_000)
                return -1
            },
            closeFn: { _ in
                isClosing.value = true
                return -1
            },
            errnoProvider: {
                if isClosing.value {
                    return EIO
                } else {
                    return EAGAIN
                }
            }
        )

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = CustomChildLauncher(child: child)
        let store = FakeChildOwnershipStore()
        let procEnum = SupervisorFakeProcessEnumerator()
        let portEnum = SupervisorFakeListeningPortEnumerator()
        let client = FakeLoopbackClient()

        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true
        portEnum.portsByProcess[handle] = [12345]
        client.quotaResult = .success(validQuotaSummaryJSON())

        let cleanupCollector = ReportCollector()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            onCleanupFailure: { cleanupCollector.record($0) }
        )

        _ = try await supervisor.read()
        await supervisor.shutdown()

        XCTAssertTrue(
            cleanupCollector.messages.contains(where: { $0.contains("closeMaster failed with errno \(EIO)") }),
            "closeMaster failure must be reported through onCleanupFailure: \(cleanupCollector.messages)"
        )
    }

    /// R3: Proves that AgyChildSupervisor reports abnormal drain termination through onCleanupFailure.
    func testSupervisorReportsAbnormalDrainTerminationViaOnCleanupFailure() async throws {
        let handle = ProcessHandle(pid: 9992, startTime: Date(), startTimeMicros: 1000, executablePath: binaryURL.path)
        let drainFinished = DispatchSemaphore(value: 0)

        let child = AgyLaunchedChild(
            handle: handle,
            masterFD: 56,
            readFn: { _, _, _ in
                drainFinished.signal()
                return -1
            },
            closeFn: { _ in 0 },
            errnoProvider: { EBADF }
        )

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = CustomChildLauncher(child: child)
        let store = FakeChildOwnershipStore()
        let procEnum = SupervisorFakeProcessEnumerator()
        let portEnum = SupervisorFakeListeningPortEnumerator()
        let client = FakeLoopbackClient()

        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true
        portEnum.portsByProcess[handle] = [12345]
        client.quotaResult = .success(validQuotaSummaryJSON())

        let failureReported = DispatchSemaphore(value: 0)
        let cleanupCollector = ReportCollector()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            onCleanupFailure: {
                cleanupCollector.record($0)
                failureReported.signal()
            }
        )

        _ = try await supervisor.read()

        XCTAssertEqual(drainFinished.wait(timeout: .now() + .seconds(2)), .success)
        XCTAssertEqual(failureReported.wait(timeout: .now() + .seconds(2)), .success)

        XCTAssertTrue(
            cleanupCollector.messages.contains(where: { $0.contains("terminated abnormally with errno \(EBADF)") }),
            "Abnormal drain termination must be reported through onCleanupFailure: \(cleanupCollector.messages)"
        )

        await supervisor.shutdown()
    }

    /// R2: Proves that natural EOF drain termination reports closeMaster() failure through onCleanupFailure exactly once.
    func testSupervisorReportsCloseMasterFailureOnEofDrainTermination() async throws {
        let handle = ProcessHandle(pid: 9993, startTime: Date(), startTimeMicros: 1000, executablePath: binaryURL.path)
        let drainFinished = DispatchSemaphore(value: 0)

        let child = AgyLaunchedChild(
            handle: handle,
            masterFD: 57,
            readFn: { _, _, _ in
                drainFinished.signal()
                return 0 // True EOF
            },
            closeFn: { _ in -1 },
            errnoProvider: { EIO }
        )

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = CustomChildLauncher(child: child)
        let store = FakeChildOwnershipStore()
        let procEnum = SupervisorFakeProcessEnumerator()
        let portEnum = SupervisorFakeListeningPortEnumerator()
        let client = FakeLoopbackClient()

        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true
        portEnum.portsByProcess[handle] = [12345]
        client.quotaResult = .success(validQuotaSummaryJSON())

        let failureReported = DispatchSemaphore(value: 0)
        let cleanupCollector = ReportCollector()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            onCleanupFailure: {
                cleanupCollector.record($0)
                failureReported.signal()
            }
        )

        _ = try await supervisor.read()

        XCTAssertEqual(drainFinished.wait(timeout: .now() + .seconds(2)), .success)
        XCTAssertEqual(failureReported.wait(timeout: .now() + .seconds(2)), .success)

        let closeFailureMessages = cleanupCollector.messages.filter { $0.contains("closeMaster failed with errno \(EIO)") }
        XCTAssertEqual(closeFailureMessages.count, 1, "close failure must be reported exactly once: \(cleanupCollector.messages)")

        await supervisor.shutdown()

        let postShutdownMessages = cleanupCollector.messages.filter { $0.contains("closeMaster failed with errno \(EIO)") }
        XCTAssertEqual(postShutdownMessages.count, 1, "close failure must NOT be reported a second time during shutdown: \(cleanupCollector.messages)")
    }

    /// R2: Proves that hangup drain termination (PTY slave closed) reports closeMaster() failure through onCleanupFailure exactly once.
    func testSupervisorReportsCloseMasterFailureOnHangupDrainTermination() async throws {
        let handle = ProcessHandle(pid: 9994, startTime: Date(), startTimeMicros: 1000, executablePath: binaryURL.path)
        let drainFinished = DispatchSemaphore(value: 0)
        let isClosing = SupervisorDrainFlag()

        let child = AgyLaunchedChild(
            handle: handle,
            masterFD: 58,
            readFn: { _, _, _ in
                drainFinished.signal()
                return -1
            },
            closeFn: { _ in
                isClosing.value = true
                return -1
            },
            errnoProvider: {
                if isClosing.value {
                    return EINVAL
                }
                return EIO
            }
        )

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = CustomChildLauncher(child: child)
        let store = FakeChildOwnershipStore()
        let procEnum = SupervisorFakeProcessEnumerator()
        let portEnum = SupervisorFakeListeningPortEnumerator()
        let client = FakeLoopbackClient()

        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true
        portEnum.portsByProcess[handle] = [12345]
        client.quotaResult = .success(validQuotaSummaryJSON())

        let failureReported = DispatchSemaphore(value: 0)
        let cleanupCollector = ReportCollector()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            onCleanupFailure: {
                cleanupCollector.record($0)
                failureReported.signal()
            }
        )

        _ = try await supervisor.read()

        XCTAssertEqual(drainFinished.wait(timeout: .now() + .seconds(2)), .success)
        XCTAssertEqual(failureReported.wait(timeout: .now() + .seconds(2)), .success)

        let closeFailureMessages = cleanupCollector.messages.filter { $0.contains("closeMaster failed with errno \(EINVAL)") }
        XCTAssertEqual(closeFailureMessages.count, 1, "close failure must be reported exactly once: \(cleanupCollector.messages)")

        await supervisor.shutdown()

        let postShutdownMessages = cleanupCollector.messages.filter { $0.contains("closeMaster failed with errno \(EINVAL)") }
        XCTAssertEqual(postShutdownMessages.count, 1, "close failure must NOT be reported a second time during shutdown: \(cleanupCollector.messages)")
    }

    /// R3: Proves that when discardLaunchedChild establishes process death, the ownership record is deleted
    /// even if master descriptor close fails.
    func testDiscardLaunchedChildDeletesOwnershipRecordWhenProcessDeathEstablishedEvenIfMasterCloseFails() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: 9995, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)

        let child = AgyLaunchedChild(
            handle: handle,
            masterFD: 77,
            readFn: { _, _, _ in 0 },
            closeFn: { _ in -1 },
            errnoProvider: { EIO }
        )
        let launcher = CustomChildLauncher(child: child)
        let store = FakeChildOwnershipStore()
        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let signalCollector = SignalCollector()
        let taskBox = SupervisorTaskBox()
        store.onSave = {
            taskBox.cancel()
        }

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: SupervisorFakeListeningPortEnumerator(),
            loopbackClient: FakeLoopbackClient(),
            shutdownTimeout: 0.05,
            signalSender: { pid, sig in
                signalCollector.record(pid: pid, signal: sig)
                procEnum.aliveMap[handle] = false
                return 0
            }
        )

        let readTask = Task {
            try await supervisor.read()
        }
        taskBox.set(readTask)

        do {
            _ = try await readTask.value
            XCTFail("read() must throw when cancelled post-save")
        } catch let failure as ReadFailure {
            guard case .transport(let msg) = failure else {
                return XCTFail("Expected .transport, got \(failure)")
            }
            XCTAssertTrue(msg.contains("closeMaster failed with errno \(EIO)"), "close failure must be preserved: \(msg)")
        } catch {
            XCTFail("Expected ReadFailure.transport, got \(error)")
        }

        XCTAssertEqual(store.deleteCount, 1, "ownership record must be deleted because process death was established")
        XCTAssertNil(store.load(), "record must not persist for a dead process")
        XCTAssertTrue(signalCollector.recorded.contains { $0.0 == 9995 && $0.1 == SIGTERM }, "signal path must have run")
    }

    /// G1 / W1 / X1: Proves that when parent slave close fails:
    /// 1. The supervisor saves the ownership record despite the close failure;
    /// 2. The drain starts and executes a nonterminal EAGAIN/EWOULDBLOCK read handshake;
    /// 3. With the slave descriptor genuinely retained, drain() remains live and does not close masterFD prematurely;
    /// 4. onCleanupFailure receives exactly one diagnostic naming descriptor role, errno, and indeterminate state;
    /// 5. On shutdown, coordinated teardown cancels the drain, closes masterFD, and deletes the ownership record.
    func testSupervisorSavesRecordAndReportsSlaveCloseFailureViaOnCleanupFailure() async throws {
        let closeCount = SupervisorIntBox()
        closeCount.value = 0
        let closeFailed = SupervisorDrainFlag()
        let drainPolledNonterminal = DispatchSemaphore(value: 0)
        let drainPolledFlag = SupervisorDrainFlag()
        let slaveFDBox = SupervisorIntBox()
        slaveFDBox.value = -1

        let launcher = AgyProcessLauncher(
            ptyOpener: { master, slave in
                let res = openpty(master, slave, nil, nil, nil)
                if res == 0 {
                    slaveFDBox.value = slave.pointee
                }
                return res
            },
            errnoProvider: {
                if closeFailed.value {
                    closeFailed.value = false
                    return EIO
                }
                let currentErr = errno
                if (currentErr == EAGAIN || currentErr == EWOULDBLOCK) && !drainPolledFlag.value {
                    drainPolledFlag.value = true
                    drainPolledNonterminal.signal()
                }
                return currentErr
            },
            closeFn: { fd in
                let count = closeCount.value
                closeCount.value = count + 1
                if count == 0 {
                    // Fail the first close call, which is the parent closing slaveFD
                    // Intentionally do not close fd here so the slave descriptor is genuinely retained.
                    closeFailed.value = true
                    return -1
                }
                return Darwin.close(fd)
            }
        )

        final class SupervisorTestProcEnum: ProcessEnumerator, @unchecked Sendable {
            private let lock = NSLock()
            private var alive = true
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
                let allPIDs = try DarwinProcessEnumerator.runPIDs { proc_listallpids($0, $1) }
                return allPIDs.map { pid in
                    ProcessHandle(pid: pid, startTime: Date(), startTimeMicros: 1000, executablePath: path)
                }
            }
            func isAlive(_ process: ProcessHandle) throws -> Bool {
                lock.lock(); defer { lock.unlock() }
                return alive
            }
            func markDead() {
                lock.lock(); defer { lock.unlock() }
                alive = false
            }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        final class AnyPortEnumerator: ListeningPortEnumerator, Sendable {
            func listeningTCPPorts(for process: ProcessHandle) throws -> [Int] { [12345] }
        }

        let procEnum = SupervisorTestProcEnum()
        let portEnum = AnyPortEnumerator()
        let client = FakeLoopbackClient()
        client.quotaResult = .success(validQuotaSummaryJSON())

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let store = FakeChildOwnershipStore()
        let cleanupCollector = ReportCollector()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            signalSender: { pid, sig in
                procEnum.markDead()
                return Darwin.kill(pid, sig)
            },
            onCleanupFailure: { cleanupCollector.record($0) }
        )

        defer {
            if slaveFDBox.value >= 0 {
                Darwin.close(slaveFDBox.value)
            }
            if let saved = store.load() {
                kill(saved.pid, SIGKILL)
            }
        }

        _ = try await supervisor.read()

        // 1. Ownership record must be saved despite slave close failure
        guard let savedRecord = store.load() else {
            return XCTFail("Ownership record must be saved even when slave close failed")
        }
        XCTAssertGreaterThan(savedRecord.pid, 0)
        XCTAssertEqual(savedRecord.startTimeMicros, 1000)

        // 2. Handshake: verify drain has actually started and executed at least one nonterminal poll
        let polled: DispatchTimeoutResult = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: drainPolledNonterminal.wait(timeout: .now() + .seconds(2)))
            }
        }
        XCTAssertEqual(polled, .success, "drain must have started and executed at least one nonterminal EAGAIN/EWOULDBLOCK read")

        // 3. The drain has NOT terminated on its own before shutdown: masterFD has not been closed by drain()
        // closeCount at this point is exactly 1 (the initial failed slave close attempt)
        XCTAssertEqual(closeCount.value, 1, "drain must remain live with retained slave and not close masterFD prematurely before shutdown")

        // 4. onCleanupFailure received exactly one report naming role, errno, and indeterminate state
        XCTAssertEqual(cleanupCollector.messages.count, 1, "Must report slave close failure exactly once: \(cleanupCollector.messages)")
        let msg = cleanupCollector.messages.first ?? ""
        XCTAssertTrue(msg.contains("close(slaveFD)"), "Must name descriptor role: \(msg)")
        XCTAssertTrue(msg.contains("failed with errno \(EIO)"), "Must name errno: \(msg)")
        XCTAssertTrue(
            msg.contains("The descriptor's state is indeterminate; EOF or hangup may not propagate, so coordinated cancellation from the supervisor may be required."),
            "Must explain indeterminate consequence: \(msg)"
        )

        // 5. Shutdown cancels drain, terminates active child, closes masterFD, and deletes record
        await supervisor.shutdown()
        XCTAssertEqual(closeCount.value, 2, "supervisor shutdown must close masterFD during teardown")
        XCTAssertEqual(cleanupCollector.messages.count, 1, "Must not re-report slave close failure on shutdown")
        XCTAssertNil(store.load(), "Ownership record must be deleted on clean shutdown")
    }

    func testSupervisorGeneratesWellFormedCsrfNonceAndPassesToLauncher() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001]

        let client = FakeLoopbackClient()
        client.quotaResult = .success(validQuotaSummaryJSON())

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 2.0
        )

        let reading = try await supervisor.read()
        XCTAssertEqual(reading.windows.count, 4)
        XCTAssertEqual(launcher.launchCount, 1)

        // 1. Assert launcher received non-nil CSRF token in request
        guard let launchRequest = launcher.lastLaunchRequest else {
            return XCTFail("Launcher must have recorded a launch request")
        }
        guard let csrfToken = launchRequest.csrfToken else {
            return XCTFail("Supervisor must generate and pass a non-nil CSRF token to launcher")
        }

        // 2. Assert token is exactly 64 lowercase hex characters
        let nonce = csrfToken.reveal()
        XCTAssertEqual(nonce.count, 64, "CSRF nonce must be exactly 64 characters")
        let hexSet = CharacterSet(charactersIn: "0123456789abcdef")
        XCTAssertTrue(nonce.unicodeScalars.allSatisfy { hexSet.contains($0) }, "Nonce must be lowercase hex: \(nonce)")
        XCTAssertNotEqual(nonce, String(repeating: "0", count: 64), "Nonce must not be all zeros")

        // 3. Assert loopback client received the matching token during readiness
        XCTAssertEqual(client.receivedCsrfTokens.count, 1)
        guard let receivedToken = client.receivedCsrfTokens.first else {
            return XCTFail("Loopback client must have received a token")
        }
        XCTAssertEqual(receivedToken?.reveal(), nonce, "Loopback client must receive the launched CSRF token")
    }

    func testReadinessProbeSendsLaunchedCsrfToken() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001]

        let client = FakeLoopbackClient()
        client.quotaResult = .success(validQuotaSummaryJSON())

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 2.0
        )

        let reading = try await supervisor.read()
        XCTAssertEqual(reading.windows.count, 4)

        // Assert launch token is non-nil and well-formed before comparing
        guard let launchedToken = launcher.lastLaunchRequest?.csrfToken else {
            return XCTFail("Launch request CSRF token must not be nil")
        }
        let launchedNonce = launchedToken.reveal()
        XCTAssertEqual(launchedNonce.count, 64, "Launched nonce must be 64 characters")

        // Assert loopback client received exactly one request carrying the launched token
        XCTAssertEqual(client.receivedCsrfTokens.count, 1)
        guard let tokenOpt = client.receivedCsrfTokens.first, let receivedToken = tokenOpt else {
            return XCTFail("Readiness probe must send a non-nil CSRF token to loopback client")
        }
        XCTAssertEqual(receivedToken.reveal(), launchedNonce, "Readiness probe must send the exact launched CSRF token")
    }

    func testWarmReadReusesLaunchedCsrfToken() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001]

        let client = FakeLoopbackClient()
        client.quotaResult = .success(validQuotaSummaryJSON())

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 2.0
        )

        // First read (cold read with readiness probe)
        let reading1 = try await supervisor.read()
        XCTAssertEqual(reading1.windows.count, 4)
        XCTAssertEqual(launcher.launchCount, 1)

        guard let launchedToken = launcher.lastLaunchRequest?.csrfToken else {
            return XCTFail("Launch request CSRF token must not be nil")
        }
        let launchedNonce = launchedToken.reveal()
        XCTAssertEqual(launchedNonce.count, 64)

        // Second read (warm read)
        let reading2 = try await supervisor.read()
        XCTAssertEqual(reading2.windows.count, 4)
        XCTAssertEqual(launcher.launchCount, 1, "Warm read must not spawn a new process")

        // Assert both readiness and warm read received the matching token
        XCTAssertEqual(client.receivedCsrfTokens.count, 2)
        guard let warmReceivedToken = client.receivedCsrfTokens[1] else {
            return XCTFail("Warm read must send a non-nil CSRF token to loopback client")
        }
        XCTAssertEqual(warmReceivedToken.reveal(), launchedNonce, "Warm read must reuse the exact launched CSRF token")
    }

    func testReadinessMatchingTokenSurvivesCold500() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001]

        let clock = TestWallClock()
        let sleeper = PollingAdvanceSleeper(clock: clock)

        final class Retry500Client: AntigravityLoopbackClient, @unchecked Sendable {
            private let lock = NSLock()
            private var attemptCount = 0
            private var recordedTokens: [SecretString?] = []

            private func recordAttempt(csrfToken: SecretString?) -> Int {
                lock.lock()
                defer { lock.unlock() }
                attemptCount += 1
                recordedTokens.append(csrfToken)
                return attemptCount
            }

            func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }

            func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
                try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken, onNetworkErrorCode: nil)
            }

            func retrieveUserQuotaSummary(
                port: Int,
                csrfToken: SecretString?,
                onNetworkErrorCode: (@Sendable (Int) -> Void)?
            ) async throws -> Data {
                let attempt = recordAttempt(csrfToken: csrfToken)
                if attempt == 1 {
                    throw ReadFailure.transport("HTTP 500")
                }
                return validQuotaSummaryJSON()
            }

            func getReceivedTokens() -> [SecretString?] {
                lock.lock()
                defer { lock.unlock() }
                return recordedTokens
            }
        }

        let client = Retry500Client()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            wallClock: clock,
            sleeper: sleeper,
            readinessTimeout: 10.0
        )

        let reading = try await supervisor.read()
        XCTAssertEqual(reading.windows.count, 4)

        // Exactly one process spawned despite cold 500 retry
        XCTAssertEqual(launcher.launchCount, 1, "Cold 500 retry must not trigger an extra spawn")

        guard let launchedToken = launcher.lastLaunchRequest?.csrfToken else {
            return XCTFail("Launch request CSRF token must not be nil")
        }
        let launchedNonce = launchedToken.reveal()
        XCTAssertEqual(launchedNonce.count, 64)

        // Exactly two attempts: attempt 1 failed with 500, attempt 2 succeeded
        let tokens = client.getReceivedTokens()
        XCTAssertEqual(tokens.count, 2, "Readiness probe must make two attempts")
        guard tokens.count == 2 else { return }
        XCTAssertEqual(tokens[0]?.reveal(), launchedNonce, "Attempt 1 (failed with 500) must carry the matching CSRF token")
        XCTAssertEqual(tokens[1]?.reveal(), launchedNonce, "Attempt 2 (succeeded) must carry the matching CSRF token")
    }

    func testSupervisorReplacementHelperGetsFreshNonce() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle1 = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle1

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle1]
        procEnum.aliveMap[handle1] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle1] = [50001]

        let client = FakeLoopbackClient()
        client.quotaResult = .success(validQuotaSummaryJSON())

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 2.0
        )

        // First read: spawns child 1
        let reading1 = try await supervisor.read()
        XCTAssertEqual(reading1.windows.count, 4)
        XCTAssertEqual(launcher.launchCount, 1)
        guard let token1 = launcher.lastLaunchRequest?.csrfToken?.reveal() else {
            return XCTFail("Helper 1 must have CSRF token")
        }
        XCTAssertEqual(token1.count, 64)

        // Child 1 dies
        procEnum.aliveMap[handle1] = false

        // Configure launcher for child 2
        launcher.launchedPid = 9999
        let handle2 = ProcessHandle(pid: 9999, startTime: Date(), startTimeMicros: 2000, executablePath: canonicalPath)
        launcher.launchedHandle = handle2
        procEnum.matchingProcesses = [handle2]
        procEnum.aliveMap[handle2] = true
        portEnum.portsByProcess[handle2] = [50001]

        // Second read: detects child 1 dead, spawns child 2
        let reading2 = try await supervisor.read()
        XCTAssertEqual(reading2.windows.count, 4)
        XCTAssertEqual(launcher.launchCount, 2, "Must spawn replacement helper after child death")

        guard let token2 = launcher.lastLaunchRequest?.csrfToken?.reveal() else {
            return XCTFail("Helper 2 must have CSRF token")
        }
        XCTAssertEqual(token2.count, 64)

        // Assert fresh nonces: token1 != token2
        XCTAssertNotEqual(token1, token2, "Replacement helper must receive a fresh distinct CSRF nonce")

        // Assert loopback client received token1 on read 1 and token2 on read 2
        XCTAssertEqual(client.receivedCsrfTokens.count, 2)
        guard client.receivedCsrfTokens.count == 2 else { return }
        XCTAssertEqual(client.receivedCsrfTokens[0]?.reveal(), token1)
        XCTAssertEqual(client.receivedCsrfTokens[1]?.reveal(), token2)
    }

    func testTokenDoesNotLeakToArtifactsOrErrors() async throws {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        launcher.slaveCloseErrno = EIO
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001]

        let portCollector = ReportCollector()
        let cleanupCollector = ReportCollector()

        // Configure client to fail with a typed error
        let client = FakeLoopbackClient()
        client.quotaResult = .failure(ReadFailure.transport("HTTP 500"))

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            readinessTimeout: 0.05,
            onCleanupFailure: { msg in cleanupCollector.record(msg) },
            onPortDiagnostic: { msg in portCollector.record(msg) }
        )

        var capturedErrorString: String?
        do {
            _ = try await supervisor.read()
            XCTFail("Expected read to fail")
        } catch {
            capturedErrorString = String(describing: error)
        }

        guard let launchedToken = launcher.lastLaunchRequest?.csrfToken else {
            return XCTFail("Launch request CSRF token must not be nil")
        }
        let rawNonce = launchedToken.reveal()
        XCTAssertEqual(rawNonce.count, 64)

        // 1. Ownership store sink
        let savedRecord = try XCTUnwrap(store.savedRecord, "Ownership record must be saved during spawn")
        let recordDesc = String(describing: savedRecord)
        XCTAssertFalse(
            recordDesc.contains(rawNonce),
            "Ownership store record must not contain raw CSRF token: \(recordDesc)"
        )
        XCTAssertFalse(
            savedRecord.executablePath.contains(rawNonce),
            "Ownership record path must not contain raw CSRF token: \(savedRecord.executablePath)"
        )

        // 2. Port diagnostic sink
        XCTAssertFalse(portCollector.messages.isEmpty, "Port diagnostic messages must be emitted on failure")
        for msg in portCollector.messages {
            XCTAssertFalse(
                msg.contains(rawNonce),
                "Port diagnostic message must not contain raw CSRF token: \(msg)"
            )
        }

        // 3. Cleanup failure sink (stimulated via launcher.slaveCloseErrno = EIO)
        XCTAssertFalse(cleanupCollector.messages.isEmpty, "Cleanup failure message must be emitted when slave close fails")
        for msg in cleanupCollector.messages {
            XCTAssertFalse(
                msg.contains(rawNonce),
                "Cleanup failure message must not contain raw CSRF token: \(msg)"
            )
        }

        // 4. Error sink
        let errorDesc = try XCTUnwrap(capturedErrorString, "Read failure must be captured")
        XCTAssertFalse(
            errorDesc.contains(rawNonce),
            "Error description must not contain raw CSRF token: \(errorDesc)"
        )
    }

    // MARK: - Antigravity HTTP Rejection Evidence Matrix Tests

    private final class HTTPTestSummaryRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func record(_ s: String) { lock.lock(); defer { lock.unlock() }; items.append(s) }
        func getSummaries() -> [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private final class HTTPTestDiagnosticClient: AntigravityLoopbackClient, @unchecked Sendable {
        struct AttemptResponse: Sendable {
            let status: Int?
            let result: Result<Data, Error>
            let urlCode: Int?
            let neverComplete: Bool
            let onStatusDelivered: (@Sendable () -> Void)?

            init(
                status: Int?,
                result: Result<Data, Error>,
                urlCode: Int? = nil,
                neverComplete: Bool = false,
                onStatusDelivered: (@Sendable () -> Void)? = nil
            ) {
                self.status = status
                self.result = result
                self.urlCode = urlCode
                self.neverComplete = neverComplete
                self.onStatusDelivered = onStatusDelivered
            }
        }

        private let lock = NSLock()
        private var responsesByPort: [Int: [AttemptResponse]] = [:]

        func setResponses(for port: Int, _ responses: [AttemptResponse]) {
            lock.lock()
            defer { lock.unlock() }
            responsesByPort[port] = responses
        }

        func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool { true }

        func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
            try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken, onNetworkErrorCode: nil, onHTTPStatus: nil)
        }

        func retrieveUserQuotaSummary(
            port: Int,
            csrfToken: SecretString?,
            onNetworkErrorCode: (@Sendable (Int) -> Void)?
        ) async throws -> Data {
            try await retrieveUserQuotaSummary(port: port, csrfToken: csrfToken, onNetworkErrorCode: onNetworkErrorCode, onHTTPStatus: nil)
        }

        func retrieveUserQuotaSummary(
            port: Int,
            csrfToken: SecretString?,
            onNetworkErrorCode: (@Sendable (Int) -> Void)?,
            onHTTPStatus: (@Sendable (Int) -> Void)?
        ) async throws -> Data {
            lock.lock()
            let resp: AttemptResponse
            if var list = responsesByPort[port], !list.isEmpty {
                resp = list.removeFirst()
                responsesByPort[port] = list
            } else {
                resp = AttemptResponse(status: 200, result: .success(validQuotaSummaryJSON()), urlCode: nil)
            }
            lock.unlock()

            if let code = resp.urlCode {
                onNetworkErrorCode?(code)
            }
            if let status = resp.status {
                onHTTPStatus?(status)
            }
            resp.onStatusDelivered?()
            if resp.neverComplete {
                try await Task.sleep(for: .seconds(60))
            }
            return try resp.result.get()
        }
    }

    private func makeHTTPTestHarness(
        ports: [Int],
        client: HTTPTestDiagnosticClient,
        recorder: HTTPTestSummaryRecorder,
        clock: (any WallClock)? = nil,
        sleeper: (any Sleeper)? = nil,
        readinessTimeout: TimeInterval = 2.0
    ) -> (supervisor: AgyChildSupervisor, handle: ProcessHandle, procEnum: SupervisorFakeProcessEnumerator) {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = SupervisorFakeProcessEnumerator()
        procEnum.matchingProcesses = [handle]
        procEnum.aliveMap[handle] = true

        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = ports

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            wallClock: clock ?? SystemWallClock(),
            sleeper: sleeper ?? SystemSleeper(),
            readinessTimeout: readinessTimeout,
            onPortDiagnostic: { summary in recorder.record(summary) }
        )

        return (supervisor, handle, procEnum)
    }

    func testWarmReadHTTP401PrecedenceOverLaterTLSTransportFailure() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let harness = makeHTTPTestHarness(ports: [50001, 50002], client: client, recorder: recorder)

        // Read 1: cold read succeeds on default
        let r1 = try await harness.supervisor.read()
        XCTAssertEqual(r1.windows.count, 4)

        // Warm read configuration: 50001 returns 401, 50002 returns TLS connection failure
        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(
                status: 401,
                result: .failure(ReadFailure.transport("Antigravity quota request returned HTTP 401")),
                urlCode: nil
            )
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(
                status: nil,
                result: .failure(ReadFailure.transport("Antigravity loopback connection failed")),
                urlCode: -1004
            )
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected warm read to fail")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity quota request returned HTTP 401", "HTTP 401 must outrank later TLS failure")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=warm attempts=[port=50001,kind=transport,url=none,http=401;port=50002,kind=transport,url=-1004,http=none] omitted=0"
        )
    }

    func testWarmReadHTTP401PrecedenceOverEarlierTLSTransportFailure() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let harness = makeHTTPTestHarness(ports: [50001, 50002], client: client, recorder: recorder)

        let r1 = try await harness.supervisor.read()
        XCTAssertEqual(r1.windows.count, 4)

        // 50001 returns TLS failure, 50002 returns HTTP 401
        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(
                status: nil,
                result: .failure(ReadFailure.transport("Antigravity loopback connection failed")),
                urlCode: -1004
            )
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(
                status: 401,
                result: .failure(ReadFailure.transport("Antigravity quota request returned HTTP 401")),
                urlCode: nil
            )
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected warm read to fail")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity quota request returned HTTP 401", "HTTP 401 must outrank earlier TLS failure")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=warm attempts=[port=50001,kind=transport,url=-1004,http=none;port=50002,kind=transport,url=none,http=401] omitted=0"
        )
    }

    func testWarmReadCompletionOrderBetween401And500() async throws {
        // Scenario A: 401 then 500 -> 500 wins
        do {
            let client = HTTPTestDiagnosticClient()
            let recorder = HTTPTestSummaryRecorder()
            let harness = makeHTTPTestHarness(ports: [50001, 50002], client: client, recorder: recorder)
            _ = try await harness.supervisor.read()

            client.setResponses(for: 50001, [
                HTTPTestDiagnosticClient.AttemptResponse(status: 401, result: .failure(ReadFailure.transport("HTTP 401")), urlCode: nil)
            ])
            client.setResponses(for: 50002, [
                HTTPTestDiagnosticClient.AttemptResponse(status: 500, result: .failure(ReadFailure.transport("HTTP 500")), urlCode: nil)
            ])

            do {
                _ = try await harness.supervisor.read()
                XCTFail("Expected failure")
            } catch let ReadFailure.transport(msg) {
                XCTAssertEqual(msg, "HTTP 500", "Completion order: later 500 supersedes earlier 401")
            }
        }

        // Scenario B: 500 then 401 -> 401 wins
        do {
            let client = HTTPTestDiagnosticClient()
            let recorder = HTTPTestSummaryRecorder()
            let harness = makeHTTPTestHarness(ports: [50001, 50002], client: client, recorder: recorder)
            _ = try await harness.supervisor.read()

            client.setResponses(for: 50001, [
                HTTPTestDiagnosticClient.AttemptResponse(status: 500, result: .failure(ReadFailure.transport("HTTP 500")), urlCode: nil)
            ])
            client.setResponses(for: 50002, [
                HTTPTestDiagnosticClient.AttemptResponse(status: 401, result: .failure(ReadFailure.transport("HTTP 401")), urlCode: nil)
            ])

            do {
                _ = try await harness.supervisor.read()
                XCTFail("Expected failure")
            } catch let ReadFailure.transport(msg) {
                XCTAssertEqual(msg, "HTTP 401", "Completion order: later 401 supersedes earlier 500")
            }
        }
    }

    func testWarmReadHTTP200InvalidPayloadPrecedenceOverLaterTLS() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let harness = makeHTTPTestHarness(ports: [50001, 50002], client: client, recorder: recorder)
        _ = try await harness.supervisor.read()

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(
                status: 200,
                result: .failure(ReadFailure.invalidPayload("Antigravity response was not valid JSON")),
                urlCode: nil
            )
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(
                status: nil,
                result: .failure(ReadFailure.transport("Antigravity loopback connection failed")),
                urlCode: -1004
            )
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected failure")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "Antigravity response was not valid JSON", "HTTP 200 payload failure is HTTP evidence and outranks TLS failure")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=warm attempts=[port=50001,kind=invalidPayload,url=none,http=200;port=50002,kind=transport,url=-1004,http=none] omitted=0"
        )
    }

    func testWarmReadNoHTTPStatusPreservesExistingLastFailurePolicy() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let harness = makeHTTPTestHarness(ports: [50001, 50002], client: client, recorder: recorder)
        _ = try await harness.supervisor.read()

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("TLS failure on 50001")), urlCode: -1004)
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("TLS failure on 50002")), urlCode: -1001)
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "TLS failure on 50002", "When no HTTP evidence exists, last completed failure policy is preserved")
        }
    }

    func testWarmReadHTTPFailureFollowedByLaterPortSuccessReturnsImmediately() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let harness = makeHTTPTestHarness(ports: [50001, 50002], client: client, recorder: recorder)
        _ = try await harness.supervisor.read()

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(status: 401, result: .failure(ReadFailure.transport("HTTP 401")), urlCode: nil)
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(status: 200, result: .success(validQuotaSummaryJSON()), urlCode: nil)
        ])

        let reading = try await harness.supervisor.read()
        XCTAssertEqual(reading.windows.count, 4, "Later success returns immediately")

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=warm attempts=[port=50001,kind=transport,url=none,http=401] omitted=0"
        )
    }

    func testWarmReadHTTPFailureBeyondEightAttemptLogCapRetainedByReducer() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let ports = Array(50001...50010)
        let harness = makeHTTPTestHarness(ports: ports, client: client, recorder: recorder)
        _ = try await harness.supervisor.read()

        for p in 50001...50008 {
            client.setResponses(for: p, [
                HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("TLS fail \(p)")), urlCode: -1004)
            ])
        }
        client.setResponses(for: 50009, [
            HTTPTestDiagnosticClient.AttemptResponse(status: 401, result: .failure(ReadFailure.transport("HTTP 401 on 50009")), urlCode: nil)
        ])
        client.setResponses(for: 50010, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("TLS fail 50010")), urlCode: -1004)
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "HTTP 401 on 50009", "Reducer must retain 9th HTTP failure over 10th non-HTTP failure even when omitted from the 8-attempt diagnostic cap")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        let summary = try XCTUnwrap(summaries.first)
        XCTAssertTrue(summary.contains("omitted=2"), "Attempts 9 and 10 must increment omittedCount to 2")
        XCTAssertFalse(summary.contains("50009"), "9th attempt must not appear in capped summary")
        XCTAssertFalse(summary.contains("50010"), "10th attempt must not appear in capped summary")
    }

    func testWarmReadCancellationWithRetainedHTTP401FlushesDiagnosticWithoutCancelledAttempt() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let harness = makeHTTPTestHarness(ports: [50001, 50002], client: client, recorder: recorder)
        _ = try await harness.supervisor.read()

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(status: 401, result: .failure(ReadFailure.transport("HTTP 401 on 50001")), urlCode: nil)
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(CancellationError()), urlCode: nil)
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=warm attempts=[port=50001,kind=transport,url=none,http=401] omitted=0",
            "Diagnostic must flush earlier 401 failure without manufacturing a cancelled attempt row"
        )
    }

    func testWarmReadWireFailureWithDeadChildTakesPrecedenceOverEarlierHTTP401() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let harness = makeHTTPTestHarness(ports: [50001, 50002], client: client, recorder: recorder)
        _ = try await harness.supervisor.read()

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(status: 401, result: .failure(ReadFailure.transport("HTTP 401 on 50001")), urlCode: nil)
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("TLS fail on 50002")), urlCode: -1004)
        ])

        // Call 1: warm pre-check returns true. Call 2: post-failure check returns false (child died during wire read)
        harness.procEnum.aliveSequence = [true, false]

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected providerSpawnFailed")
        } catch let ReadFailure.unavailable(reason) {
            guard case .providerSpawnFailed(let msg) = reason else {
                XCTFail("Expected providerSpawnFailed, got \(reason)")
                return
            }
            XCTAssertTrue(msg.contains("warm child process died"), "Child death must take precedence over earlier HTTP 401")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=warm attempts=[port=50001,kind=transport,url=none,http=401;port=50002,kind=transport,url=-1004,http=none] omitted=0"
        )
    }

    func testWarmReadWireFailureWithInspectionFailureTakesPrecedenceOverEarlierHTTP401() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let harness = makeHTTPTestHarness(ports: [50001, 50002], client: client, recorder: recorder)
        _ = try await harness.supervisor.read()

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(status: 401, result: .failure(ReadFailure.transport("HTTP 401 on 50001")), urlCode: nil)
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("TLS fail on 50002")), urlCode: -1004)
        ])

        // Call 1: warm pre-check returns nil (alive). Call 2: post-failure check throws inspection error
        harness.procEnum.isAliveErrors = [nil, POSIXError(.EACCES)]

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected inspection failure transport error")
        } catch let ReadFailure.transport(msg) {
            XCTAssertTrue(msg.contains("Antigravity process inspection failed"), "Inspection failure must take precedence over earlier HTTP 401")
        }
    }

    func testWarmReadHostileUntypedErrorWithHTTPStatusSanitizesMessage() async throws {
        struct HostileUntypedError: Error, CustomStringConvertible {
            let secret = "sensitive_bearer_token_12345"
            var description: String { "Hostile error containing \(secret)" }
        }

        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let harness = makeHTTPTestHarness(ports: [50001, 50002], client: client, recorder: recorder)
        _ = try await harness.supervisor.read()

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(
                status: 500,
                result: .failure(HostileUntypedError()),
                urlCode: nil
            )
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("TLS fail on 50002")), urlCode: -1004)
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity request failed", "Untyped error with HTTP status must emit fixed non-leaking message")
            XCTAssertFalse(msg.contains("sensitive_bearer_token_12345"), "Secret text must not leak into error description")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=warm attempts=[port=50001,kind=unknown,url=none,http=500;port=50002,kind=transport,url=-1004,http=none] omitted=0"
        )
    }

    func testWarmReadRealQuotaDecoderFailureOnHTTP200OutranksLaterTLS() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let harness = makeHTTPTestHarness(ports: [50001, 50002], client: client, recorder: recorder)
        _ = try await harness.supervisor.read()

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(
                status: 200,
                result: .success(Data("{\"invalid\": \"structure\"}".utf8)),
                urlCode: nil
            )
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(
                status: nil,
                result: .failure(ReadFailure.transport("Antigravity loopback connection failed")),
                urlCode: -1004
            )
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected decoder failure")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "Payload missing or invalid 'response' object", "Real AntigravityQuotaDecoder failure on HTTP 200 outranks later TLS failure")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=warm attempts=[port=50001,kind=invalidPayload,url=none,http=200;port=50002,kind=transport,url=-1004,http=none] omitted=0"
        )
    }

    func testWarmReadInvalidStatusOutside100To599IgnoredByHTTPPreference() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let harness = makeHTTPTestHarness(ports: [50001, 50002], client: client, recorder: recorder)
        _ = try await harness.supervisor.read()

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(status: 999, result: .failure(ReadFailure.transport("invalid 999")), urlCode: nil)
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("last TLS failure")), urlCode: -1004)
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "last TLS failure", "Status 999 must not be treated as valid HTTP evidence")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=warm attempts=[port=50001,kind=transport,url=none,http=none;port=50002,kind=transport,url=-1004,http=none] omitted=0",
            "Invalid status 999 must be recorded as http=none"
        )
    }

    func testReadinessProbeHTTP401PrecedenceOverLaterTLSTransportFailure() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let clock = TestWallClock()
        let sleeper = PollingAdvanceSleeper(clock: clock)
        let harness = makeHTTPTestHarness(
            ports: [50001, 50002],
            client: client,
            recorder: recorder,
            clock: clock,
            sleeper: sleeper,
            readinessTimeout: 1.0
        )

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(status: 401, result: .failure(ReadFailure.transport("Antigravity quota request returned HTTP 401")), urlCode: nil)
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("Antigravity loopback connection failed")), urlCode: -1004)
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected readiness failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity quota request returned HTTP 401", "Readiness probe must prefer HTTP 401 over later TLS failure")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=transport,url=none,http=401;port=50002,kind=transport,url=-1004,http=none] omitted=0"
        )
    }

    func testReadinessProbeHTTP401PrecedenceOverEarlierTLSTransportFailure() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let clock = TestWallClock()
        let sleeper = PollingAdvanceSleeper(clock: clock)
        let harness = makeHTTPTestHarness(
            ports: [50001, 50002],
            client: client,
            recorder: recorder,
            clock: clock,
            sleeper: sleeper,
            readinessTimeout: 1.0
        )

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("Antigravity loopback connection failed")), urlCode: -1004)
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(status: 401, result: .failure(ReadFailure.transport("Antigravity quota request returned HTTP 401")), urlCode: nil)
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected readiness failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity quota request returned HTTP 401", "Readiness probe must prefer HTTP 401 over earlier TLS failure")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=transport,url=-1004,http=none;port=50002,kind=transport,url=none,http=401] omitted=0"
        )
    }

    func testReadinessProbeCompletionOrderBetween401And500() async throws {
        // Scenario A: 401 then 500 -> 500
        do {
            let client = HTTPTestDiagnosticClient()
            let recorder = HTTPTestSummaryRecorder()
            let clock = TestWallClock()
            let sleeper = PollingAdvanceSleeper(clock: clock)
            let harness = makeHTTPTestHarness(
                ports: [50001, 50002],
                client: client,
                recorder: recorder,
                clock: clock,
                sleeper: sleeper,
                readinessTimeout: 1.0
            )

            client.setResponses(for: 50001, [
                HTTPTestDiagnosticClient.AttemptResponse(status: 401, result: .failure(ReadFailure.transport("HTTP 401")), urlCode: nil)
            ])
            client.setResponses(for: 50002, [
                HTTPTestDiagnosticClient.AttemptResponse(status: 500, result: .failure(ReadFailure.transport("HTTP 500")), urlCode: nil)
            ])

            do {
                _ = try await harness.supervisor.read()
                XCTFail("Expected failure")
            } catch let ReadFailure.transport(msg) {
                XCTAssertEqual(msg, "HTTP 500", "Readiness completion order: later 500 supersedes earlier 401")
            }
        }

        // Scenario B: 500 then 401 -> 401
        do {
            let client = HTTPTestDiagnosticClient()
            let recorder = HTTPTestSummaryRecorder()
            let clock = TestWallClock()
            let sleeper = PollingAdvanceSleeper(clock: clock)
            let harness = makeHTTPTestHarness(
                ports: [50001, 50002],
                client: client,
                recorder: recorder,
                clock: clock,
                sleeper: sleeper,
                readinessTimeout: 1.0
            )

            client.setResponses(for: 50001, [
                HTTPTestDiagnosticClient.AttemptResponse(status: 500, result: .failure(ReadFailure.transport("HTTP 500")), urlCode: nil)
            ])
            client.setResponses(for: 50002, [
                HTTPTestDiagnosticClient.AttemptResponse(status: 401, result: .failure(ReadFailure.transport("HTTP 401")), urlCode: nil)
            ])

            do {
                _ = try await harness.supervisor.read()
                XCTFail("Expected failure")
            } catch let ReadFailure.transport(msg) {
                XCTAssertEqual(msg, "HTTP 401", "Readiness completion order: later 401 supersedes earlier 500")
            }
        }
    }

    func testReadinessProbeHTTP200InvalidPayloadPrecedenceOverLaterTLS() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let clock = TestWallClock()
        let sleeper = PollingAdvanceSleeper(clock: clock)
        let harness = makeHTTPTestHarness(
            ports: [50001, 50002],
            client: client,
            recorder: recorder,
            clock: clock,
            sleeper: sleeper,
            readinessTimeout: 1.0
        )

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(status: 200, result: .failure(ReadFailure.invalidPayload("Malformed JSON")), urlCode: nil)
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("TLS fail")), urlCode: -1004)
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected failure")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "Malformed JSON")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=invalidPayload,url=none,http=200;port=50002,kind=transport,url=-1004,http=none] omitted=0"
        )
    }

    func testReadinessProbeCold500RetriedAndFollowedBySuccessful200() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let clock = TestWallClock()
        let sleeper = PollingAdvanceSleeper(clock: clock)
        let harness = makeHTTPTestHarness(
            ports: [50001],
            client: client,
            recorder: recorder,
            clock: clock,
            sleeper: sleeper,
            readinessTimeout: 5.0
        )

        // Attempt 1: 500, Attempt 2: 200 success
        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(status: 500, result: .failure(ReadFailure.transport("HTTP 500")), urlCode: nil),
            HTTPTestDiagnosticClient.AttemptResponse(status: 200, result: .success(validQuotaSummaryJSON()), urlCode: nil)
        ])

        let reading = try await harness.supervisor.read()
        XCTAssertEqual(reading.windows.count, 4, "Cold 500 retried and followed by successful 200 must return reading")

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=transport,url=none,http=500] omitted=0"
        )
    }

    func testReadinessProbeOuterTimeoutNeverEntersReducerAndPreservesEarlierHTTP401() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let clock = TestWallClock()

        final class HandshakeCoordinator: @unchecked Sendable {
            private let lock = NSLock()
            private var statusDelivered = false

            func notifyStatusDelivered() {
                lock.lock()
                statusDelivered = true
                lock.unlock()
            }

            var isDelivered: Bool {
                lock.lock()
                defer { lock.unlock() }
                return statusDelivered
            }
        }

        let handshake = HandshakeCoordinator()

        final class EventCoordinatedTimeoutSleeper: Sleeper, @unchecked Sendable {
            let clock: TestWallClock
            let handshake: HandshakeCoordinator

            init(clock: TestWallClock, handshake: HandshakeCoordinator) {
                self.clock = clock
                self.handshake = handshake
            }

            func sleep(for duration: Duration) async throws {
                if duration > .seconds(10) {
                    try await Task.sleep(for: duration)
                    return
                }
                if duration < .seconds(1) {
                    // Loop cadence sleep: advance clock past deadline so loop terminates
                    clock.advance(by: 10.0)
                    return
                }
                // Per-port timeout sleep: check cancellation cooperatively so attempt 1's timer cancels without waiting.
                // For attempt 2, poll until status is delivered, then return to trigger timeout.
                // If handshake event is missing when deadline expires, fail the fixture!
                let start = Date()
                let timeoutSeconds = 2.0
                while Date().timeIntervalSince(start) < timeoutSeconds {
                    try Task.checkCancellation()
                    if handshake.isDelivered {
                        return
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
                XCTFail("Second attempt failed to acknowledge HTTP status delivery before timeout deadline")
                return
            }
        }

        let sleeper = EventCoordinatedTimeoutSleeper(clock: clock, handshake: handshake)
        let harness = makeHTTPTestHarness(
            ports: [50001, 50002],
            client: client,
            recorder: recorder,
            clock: clock,
            sleeper: sleeper,
            readinessTimeout: 2.0
        )

        // Port 50001: returns HTTP 401
        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(
                status: 401,
                result: .failure(ReadFailure.transport("HTTP 401 on 50001")),
                urlCode: nil
            )
        ])
        // Port 50002: delivers HTTP 502 to holder, signals handshake, then hangs until cancelled
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(
                status: 502,
                result: .failure(ReadFailure.transport("HTTP 502 on 50002")),
                urlCode: nil,
                neverComplete: true,
                onStatusDelivered: { handshake.notifyStatusDelivered() }
            )
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected readiness deadline failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "HTTP 401 on 50001", "Outer readiness timeout must not overwrite earlier completed HTTP failure")
        }

        XCTAssertTrue(handshake.isDelivered, "Second attempt must have delivered HTTP status before timeout occurred")

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=transport,url=none,http=401;port=50002,kind=deadline,url=none,http=none] omitted=0",
            "Deadline row must report http=none even if race-losing attempt populated its HTTP holder"
        )
    }

    func testReadinessProbeHTTPFailureBeyondEightAttemptLogCapRetainedByReducer() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let clock = TestWallClock()
        let sleeper = PollingAdvanceSleeper(clock: clock)
        let ports = Array(50001...50010)
        let harness = makeHTTPTestHarness(
            ports: ports,
            client: client,
            recorder: recorder,
            clock: clock,
            sleeper: sleeper,
            readinessTimeout: 1.0
        )

        for p in 50001...50008 {
            client.setResponses(for: p, [
                HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("TLS fail \(p)")), urlCode: -1004)
            ])
        }
        client.setResponses(for: 50009, [
            HTTPTestDiagnosticClient.AttemptResponse(status: 401, result: .failure(ReadFailure.transport("HTTP 401 on 50009")), urlCode: nil)
        ])
        client.setResponses(for: 50010, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("TLS fail 50010")), urlCode: -1004)
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected readiness failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "HTTP 401 on 50009", "Readiness reducer must retain 9th HTTP failure over 10th non-HTTP failure beyond the 8-attempt diagnostic cap")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        let summary = try XCTUnwrap(summaries.first)
        XCTAssertTrue(summary.contains("omitted=2"), "Readiness attempts 9 and 10 must increment omittedCount to 2")
        XCTAssertFalse(summary.contains("50009"), "9th attempt must not appear in capped summary")
        XCTAssertFalse(summary.contains("50010"), "10th attempt must not appear in capped summary")
    }

    func testReadinessProbeInspectionFailureTakesPrecedenceOverEarlierHTTP401() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let clock = TestWallClock()
        let sleeper = PollingAdvanceSleeper(clock: clock)
        let harness = makeHTTPTestHarness(
            ports: [50001, 50002],
            client: client,
            recorder: recorder,
            clock: clock,
            sleeper: sleeper,
            readinessTimeout: 1.0
        )

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(status: 401, result: .failure(ReadFailure.transport("HTTP 401 on 50001")), urlCode: nil)
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("TLS fail on 50002")), urlCode: -1004)
        ])

        // Call 1 (start of probe): alive. Call 2 (second iteration after port 50001 fails HTTP 401): inspection error!
        harness.procEnum.isAliveErrors = [nil, POSIXError(.EACCES)]

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected inspection failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertTrue(msg.contains("Antigravity process inspection failed"), "Inspection failure at deadline must outrank earlier HTTP 401")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=transport,url=none,http=401;port=50002,kind=transport,url=-1004,http=none] omitted=0",
            "Earlier HTTP 401 candidate failure must be recorded in diagnostic before inspection failure takes precedence"
        )
    }

    func testReadinessProbeCancellationWithRetainedHTTP401FlushesDiagnosticWithoutCancelledAttempt() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let clock = TestWallClock()
        let sleeper = PollingAdvanceSleeper(clock: clock)
        let harness = makeHTTPTestHarness(
            ports: [50001, 50002],
            client: client,
            recorder: recorder,
            clock: clock,
            sleeper: sleeper,
            readinessTimeout: 1.0
        )

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(status: 401, result: .failure(ReadFailure.transport("HTTP 401 on 50001")), urlCode: nil)
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(CancellationError()), urlCode: nil)
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=transport,url=none,http=401] omitted=0",
            "Readiness cancellation must flush earlier HTTP 401 without manufacturing a cancelled attempt row"
        )
    }

    func testReadinessProbeNoHTTPStatusPreservesExistingLastFailurePolicy() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let clock = TestWallClock()
        let sleeper = PollingAdvanceSleeper(clock: clock)
        let harness = makeHTTPTestHarness(
            ports: [50001, 50002],
            client: client,
            recorder: recorder,
            clock: clock,
            sleeper: sleeper,
            readinessTimeout: 1.0
        )

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("TLS failure on 50001")), urlCode: -1004)
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.invalidPayload("Payload failure on 50002")), urlCode: nil)
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected failure")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "Payload failure on 50002", "When no HTTP evidence exists in readiness, last completed failure policy is preserved")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=transport,url=-1004,http=none;port=50002,kind=invalidPayload,url=none,http=none] omitted=0"
        )
    }

    func testReadinessProbeHostileUntypedErrorWithHTTPStatusSanitizesMessage() async throws {
        struct HostileUntypedError: Error, CustomStringConvertible {
            let secret = "sensitive_bearer_token_12345"
            var description: String { "Hostile error containing \(secret)" }
        }

        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let clock = TestWallClock()
        let sleeper = PollingAdvanceSleeper(clock: clock)
        let harness = makeHTTPTestHarness(
            ports: [50001, 50002],
            client: client,
            recorder: recorder,
            clock: clock,
            sleeper: sleeper,
            readinessTimeout: 1.0
        )

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(
                status: 500,
                result: .failure(HostileUntypedError()),
                urlCode: nil
            )
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(status: nil, result: .failure(ReadFailure.transport("TLS fail on 50002")), urlCode: -1004)
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected failure")
        } catch let ReadFailure.transport(msg) {
            XCTAssertEqual(msg, "Antigravity request failed", "Readiness untyped error with HTTP status must emit fixed non-leaking message")
            XCTAssertFalse(msg.contains("sensitive_bearer_token_12345"), "Secret text must not leak into error description")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=unknown,url=none,http=500;port=50002,kind=transport,url=-1004,http=none] omitted=0"
        )
    }

    func testReadinessProbeRealQuotaDecoderFailureOnHTTP200OutranksLaterTLS() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let clock = TestWallClock()
        let sleeper = PollingAdvanceSleeper(clock: clock)
        let harness = makeHTTPTestHarness(
            ports: [50001, 50002],
            client: client,
            recorder: recorder,
            clock: clock,
            sleeper: sleeper,
            readinessTimeout: 1.0
        )

        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(
                status: 200,
                result: .success(Data("{\"invalid\": \"structure\"}".utf8)),
                urlCode: nil
            )
        ])
        client.setResponses(for: 50002, [
            HTTPTestDiagnosticClient.AttemptResponse(
                status: nil,
                result: .failure(ReadFailure.transport("Antigravity loopback connection failed")),
                urlCode: -1004
            )
        ])

        do {
            _ = try await harness.supervisor.read()
            XCTFail("Expected decoder failure")
        } catch let ReadFailure.invalidPayload(msg) {
            XCTAssertEqual(msg, "Payload missing or invalid 'response' object", "Readiness real AntigravityQuotaDecoder failure on HTTP 200 outranks later TLS failure")
        }

        let summaries = recorder.getSummaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(
            summaries.first,
            "[AGY-PORT-FAILURES] phase=readiness attempts=[port=50001,kind=invalidPayload,url=none,http=200;port=50002,kind=transport,url=-1004,http=none] omitted=0"
        )
    }

    func testReadinessProbeChildDeathTakesPrecedenceOverEarlierHTTP401() async throws {
        let client = HTTPTestDiagnosticClient()
        let recorder = HTTPTestSummaryRecorder()
        let clock = TestWallClock()

        final class DeathProcEnum: ProcessEnumerator, @unchecked Sendable {
            let handle: ProcessHandle
            var isAliveCallCount = 0
            let lock = NSLock()
            init(handle: ProcessHandle) { self.handle = handle }
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [handle] }
            func isAlive(_ process: ProcessHandle) throws -> Bool {
                lock.lock()
                defer { lock.unlock() }
                isAliveCallCount += 1
                // Call 1 (start of probe): alive
                // Call 2 (second iteration): dead!
                return isAliveCallCount < 2
            }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
        }

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let canonicalPath = binaryURL.resolvingSymlinksInPath().path
        let handle = ProcessHandle(pid: launcher.launchedPid, startTime: Date(), startTimeMicros: 1000, executablePath: canonicalPath)
        launcher.launchedHandle = handle

        let procEnum = DeathProcEnum(handle: handle)
        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [50001]

        let sleeper = PollingAdvanceSleeper(clock: clock)
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            wallClock: clock,
            sleeper: sleeper,
            readinessTimeout: 5.0,
            onPortDiagnostic: { summary in recorder.record(summary) }
        )

        // Attempt 1 on port 50001 fails with HTTP 401
        client.setResponses(for: 50001, [
            HTTPTestDiagnosticClient.AttemptResponse(status: 401, result: .failure(ReadFailure.transport("HTTP 401")), urlCode: nil)
        ])

        do {
            _ = try await supervisor.read()
            XCTFail("Expected child death failure")
        } catch let ReadFailure.unavailable(reason) {
            guard case .providerSpawnFailed(let msg) = reason else {
                XCTFail("Expected providerSpawnFailed, got \(reason)")
                return
            }
            XCTAssertTrue(msg.contains("child process died during readiness probe"), "Child death must take strict precedence over earlier HTTP 401")
        }
    }
}

private final class CustomChildLauncher: AgyProcessLaunching, @unchecked Sendable {
    private let child: AgyLaunchedChild

    init(child: AgyLaunchedChild) {
        self.child = child
    }

    func launch(
        request: AgyLaunchRequest,
        resolver: AgyBinaryResolver,
        processEnumerator: any ProcessEnumerator
    ) throws -> AgyLaunchedChild {
        child
    }
}

private final class SupervisorDrainFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}

private final class SupervisorIntBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int32 = 0
    var value: Int32 {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}

// MARK: - v1.3 Settings, slice 1, Task 3: suspension while Antigravity is off

/// Short sleeps (termination polls) return at once, except the first one after `armGate()`, which waits
/// for `openGate()` while its caller holds the lifecycle lock. Long sleeps are real and cancellable; the
/// ones of exactly `idleTimeout` are counted, so a test can see the idle timer being armed.
private final class SuspensionTestSleeper: Sleeper, @unchecked Sendable {
    let idleTimeout: Duration
    let gateEntered = AsyncLatch()
    private let gate = AsyncLatch()
    private let lock = NSLock()
    private var gateArmed = false
    private var _idleSleeps = 0

    init(idleTimeout: TimeInterval) { self.idleTimeout = .seconds(idleTimeout) }

    var idleSleeps: Int { lock.withLock { _idleSleeps } }
    func armGate() { lock.withLock { gateArmed = true } }
    func openGate() { gate.signal() }

    func sleep(for duration: Duration) async throws {
        if duration == idleTimeout { lock.withLock { _idleSleeps += 1 } }
        guard duration < .seconds(1) else {
            try await Task.sleep(for: duration)
            return
        }
        let waitHere = lock.withLock { () -> Bool in
            defer { gateArmed = false }
            return gateArmed
        }
        if waitHere {
            gateEntered.signal()
            await gate.wait()
        }
    }
}

/// Liveness is a mutable map, with a hook that runs inside `isAlive`, a synchronous call the supervisor
/// makes between its suspension checks.
private final class HookedProcessEnumerator: ProcessEnumerator, @unchecked Sendable {
    private let lock = NSLock()
    private var alive: [ProcessHandle: Bool] = [:]
    private var onIsAlive: (@Sendable () -> Void)?

    func setAlive(_ handle: ProcessHandle, _ value: Bool) { lock.withLock { alive[handle] = value } }
    func setOnIsAlive(_ hook: (@Sendable () -> Void)?) { lock.withLock { onIsAlive = hook } }
    func kill(pid: pid_t) { lock.withLock { for key in alive.keys where key.pid == pid { alive[key] = false } } }

    func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
        lock.withLock { alive.filter(\.value).map(\.key) }
    }
    func isAlive(_ process: ProcessHandle) throws -> Bool {
        let (hook, value) = lock.withLock { () -> ((@Sendable () -> Void)?, Bool) in
            let hook = onIsAlive
            onIsAlive = nil
            return (hook, alive[process] ?? false)
        }
        hook?()
        return value
    }
    func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
}

extension AgyChildSupervisorTests {
    private struct SuspensionRig {
        let supervisor: AgyChildSupervisor
        let launcher: FakeProcessLauncher
        let store: FakeChildOwnershipStore
        let procEnum: HookedProcessEnumerator
        let sleeper: SuspensionTestSleeper
        let signals: SignalCollector
        let handle: ProcessHandle
    }

    /// A supervisor whose launched child answers the readiness probe and dies on its first signal.
    private func makeSuspensionRig(onCleanupFailure: @escaping @Sendable (String) -> Void = { _ in }) -> SuspensionRig {
        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let handle = ProcessHandle(pid: 7777, startTime: Date(), startTimeMicros: 1000,
                                   executablePath: binaryURL.resolvingSymlinksInPath().path)
        launcher.launchedHandle = handle
        let procEnum = HookedProcessEnumerator()
        launcher.onLaunch = { procEnum.setAlive(handle, true) }
        let portEnum = SupervisorFakeListeningPortEnumerator()
        portEnum.portsByProcess[handle] = [4000]
        let client = FakeLoopbackClient()
        client.quotaResult = .success(validQuotaSummaryJSON())
        let sleeper = SuspensionTestSleeper(idleTimeout: 900)
        let signals = SignalCollector()
        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client,
            sleeper: sleeper,
            shutdownTimeout: 1,
            idleTimeout: 900,
            signalSender: { pid, sig in
                signals.record(pid: pid, signal: sig)
                procEnum.kill(pid: pid)
                return 0
            },
            onCleanupFailure: onCleanupFailure
        )
        return SuspensionRig(supervisor: supervisor, launcher: launcher, store: store, procEnum: procEnum,
                             sleeper: sleeper, signals: signals, handle: handle)
    }

    private func readThrowsCancellation(_ supervisor: AgyChildSupervisor) async -> Bool {
        do { _ = try await supervisor.read(); return false }
        catch is CancellationError { return true }
        catch { return false }
    }

    func testSuspendedSupervisorRefusesSpawn() async throws {
        let rig = makeSuspensionRig()
        await rig.supervisor.suspend()

        let refused = await readThrowsCancellation(rig.supervisor)

        XCTAssertTrue(refused)
        XCTAssertEqual(rig.launcher.launchCount, 0)
    }

    /// The read waits behind another lifecycle operation, here a startup reap whose termination poll is held.
    /// Suspension lands while it waits. Defence in depth: the read is refused by whichever suspension check
    /// it reaches first, so a mutation proof must remove every pre-launch check together.
    func testSuspendWhileReadWaitsAtLifecycleLockPreventsSpawn() async throws {
        let rig = makeSuspensionRig()
        let orphan = ProcessHandle(pid: 6666, startTime: Date(), startTimeMicros: 5000, executablePath: rig.handle.executablePath)
        rig.store.savedRecord = AgyChildRecord(pid: 6666, startTimeMicros: 5000, executablePath: rig.handle.executablePath)
        rig.procEnum.setAlive(orphan, true)
        rig.sleeper.armGate()

        let holder = Task { try await rig.supervisor.performStartupReapIfNeeded() }
        let held = await rig.sleeper.gateEntered.wait(timeoutSeconds: 5)
        XCTAssertTrue(held, "the startup reap never reached its termination poll")
        let read = Task { await self.readThrowsCancellation(rig.supervisor) }
        try await Task.sleep(for: .milliseconds(50))
        let suspension = Task { await rig.supervisor.suspend() }
        try await Task.sleep(for: .milliseconds(50))
        rig.sleeper.openGate()

        try await holder.value
        let refused = await read.value
        await suspension.value
        XCTAssertTrue(refused)
        XCTAssertEqual(rig.launcher.launchCount, 0)
    }

    /// `slaveCloseErrno` makes production call `onCleanupFailure` after the last check before publication
    /// (`AgyChildSupervisor.swift`, the slave-close report) and before the child is installed. Suspension
    /// begins inside that call, so only the check under the publication lock can catch it.
    func testSuspendAfterLastCheckBeforePublicationDiscardsChild() async throws {
        let box = SupervisorBox()
        let calls = MessageCollector()
        let rig = makeSuspensionRig(onCleanupFailure: { message in
            calls.record(message)
            if calls.recorded.count == 1 { box.value?.beginSuspension() }
        })
        box.value = rig.supervisor
        rig.launcher.slaveCloseErrno = EIO

        do {
            _ = try await rig.supervisor.read()
            XCTFail("expected the discarded child's cleanup failure")
        } catch let ReadFailure.transport(detail) {
            XCTAssertTrue(detail.contains("close(slaveFD) failed"), detail)
        }

        XCTAssertNil(rig.supervisor.getActiveChild(), "a child launched across suspension must not be installed")
        XCTAssertEqual(rig.signals.recorded.map(\.0), [rig.handle.pid], "the discarded child must be terminated")
        XCTAssertNil(rig.store.load(), "the record is deleted once death is established")
    }

    func testSuspendTerminatesWarmChildAndDoesNotRearmIdleTimer() async throws {
        let rig = makeSuspensionRig()
        _ = try await rig.supervisor.read()
        XCTAssertEqual(rig.supervisor.getActiveChild(), rig.handle)
        XCTAssertEqual(rig.sleeper.idleSleeps, 1, "precondition: the spawn armed the idle timer")

        await rig.supervisor.suspend()

        XCTAssertNil(rig.supervisor.getActiveChild())
        XCTAssertEqual(rig.signals.recorded.map(\.0), [rig.handle.pid])
        let refused = await readThrowsCancellation(rig.supervisor)
        XCTAssertTrue(refused)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(rig.sleeper.idleSleeps, 1, "nothing may arm the idle timer while suspended")
    }

    /// A warm read passes its suspension checks, then suspension begins before it resets the idle timer.
    /// The reset must do nothing, or a timer is armed for a supervisor that is meant to be idle.
    func testIdleTimerResetDoesNothingWhileSuspended() async throws {
        let rig = makeSuspensionRig()
        _ = try await rig.supervisor.read()
        XCTAssertEqual(rig.sleeper.idleSleeps, 1, "precondition: the spawn armed the idle timer")

        let supervisor = rig.supervisor
        rig.procEnum.setOnIsAlive { supervisor.beginSuspension() }
        _ = try? await rig.supervisor.read()
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(rig.sleeper.idleSleeps, 1, "resetIdleTimer armed a timer while suspended")
    }

    func testResumeAllowsSpawnAgain() async throws {
        let rig = makeSuspensionRig()
        await rig.supervisor.suspend()
        rig.supervisor.resume()

        _ = try await rig.supervisor.read()

        XCTAssertEqual(rig.launcher.launchCount, 1)
    }

    func testCancelledReadDoesNotSpawn() async throws {
        let rig = makeSuspensionRig()

        let refused = await Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return await self.readThrowsCancellation(rig.supervisor)
        }.value

        XCTAssertTrue(refused)
        XCTAssertEqual(rig.launcher.launchCount, 0)
    }
}
