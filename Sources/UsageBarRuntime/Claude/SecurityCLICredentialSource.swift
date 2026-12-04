import Darwin
import Foundation
import UsageBarDomain

/// Named execution result from the security CLI process runner.
///
/// Raw stdout contains access and refresh tokens from Claude Code credentials. To prevent
/// credential leakage into diagnostics, `SecurityExecutionOutput` implements custom descriptions
/// that report only byte counts and never string-format or expose raw child stdout or stderr.
/// Termination status of a child process, preserving the distinction between normal exit and unhandled signal.
public enum ProcessTermination: Equatable, Sendable, CustomStringConvertible {
    case exit(Int32)
    case unhandledSignal(Int32)

    public var description: String {
        switch self {
        case .exit(let code): return "exit(\(code))"
        case .unhandledSignal(let sig): return "signal(\(sig))"
        }
    }
}

public struct SecurityExecutionOutput: Sendable {
    public let termination: ProcessTermination
    public let stdoutData: Data
    public let stderr: String

    public var terminationStatus: Int32 {
        switch termination {
        case .exit(let code): return code
        case .unhandledSignal(let sig): return 128 + sig
        }
    }

    public init(termination: ProcessTermination, stdoutData: Data, stderr: String) {
        self.termination = termination
        self.stdoutData = stdoutData
        self.stderr = stderr
    }

    public init(terminationStatus: Int32, stdoutData: Data, stderr: String) {
        self.termination = .exit(terminationStatus)
        self.stdoutData = stdoutData
        self.stderr = stderr
    }
}

extension SecurityExecutionOutput: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "SecurityExecutionOutput(termination: \(termination), stdoutBytes: \(stdoutData.count), stderrBytes: \(stderr.utf8.count))"
    }

    public var debugDescription: String {
        description
    }
}

/// Failure to close a file descriptor recorded during setup, execution or teardown.
public struct CloseFailure: Equatable, Sendable, CustomStringConvertible {
    public let stage: String
    public let errno: Int32

    public init(stage: String, errno: Int32) {
        self.stage = stage
        self.errno = errno
    }

    public var description: String {
        "close failed at \(stage) with errno \(errno)"
    }
}

/// Cleanup outcomes when child teardown is evaluated.
public enum CleanupOutcome: Equatable, Sendable {
    case clean
    case unconfirmed(pid: pid_t)
    case drainTimedOut
    case statusLostECHILD
    case waitFailed(errno: Int32, unresolvedPID: pid_t)
    case signalFailed(signal: Int32, errno: Int32, unresolvedPID: pid_t)
    case closeFailed(stage: String, errno: Int32)
}

/// Errors raised by the child process runner before or during subprocess execution.
public enum SecurityProcessError: Error, Equatable, Sendable {
    case binaryNotFound(URL)
    case spawnFailed(errno: Int32)
    case incompatibleSignalDisposition(String)
    case busy
    case retainedChildUnresolved(pid: pid_t)
    case timedOut(deadline: TimeInterval, cleanup: CleanupOutcome)
    case outputCapExceeded(stream: String, bytes: Int, cleanup: CleanupOutcome = .clean)
    case outputReadFailed(stream: String, errno: Int32, cleanup: CleanupOutcome = .clean)
    case outputDrainTimedOut(childExited: Bool)
    case waitFailed(errno: Int32, unresolvedPID: pid_t? = nil)
    case signalFailed(signal: Int32, errno: Int32, unresolvedPID: pid_t? = nil)
    case closeFailed(stage: String, errno: Int32)
}

/// Runner-local error envelope carrying both a primary/child failure and a secondary FD-close failure.
public struct SecurityRunFailure: Error, Equatable, Sendable {
    public let cause: SecurityProcessError
    public let closeFailure: CloseFailure

    public init(cause: SecurityProcessError, closeFailure: CloseFailure) {
        self.cause = cause
        self.closeFailure = closeFailure
    }
}

/// Protocol for running the `/usr/bin/security` CLI or an injected test runner.
public protocol SecurityProcessRunning: Sendable {
    func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) throws -> SecurityExecutionOutput
}

/// Syscall abstraction enabling deterministic unit testing of the process runner.
public protocol SecuritySyscalls: Sendable {
    func sigaction(_ sig: Int32, _ act: UnsafePointer<sigaction>?, _ oact: UnsafeMutablePointer<sigaction>?) -> Int32
    func pipe(_ fds: UnsafeMutablePointer<Int32>) -> Int32
    func fcntl(_ fd: Int32, _ cmd: Int32, _ arg: Int32) -> Int32
    func close(_ fd: Int32) -> Int32
    func spawn(
        _ pid: UnsafeMutablePointer<pid_t>,
        _ path: String,
        _ file_actions: UnsafePointer<posix_spawn_file_actions_t?>?,
        _ attrp: UnsafePointer<posix_spawnattr_t?>?,
        _ argv: [UnsafeMutablePointer<CChar>?],
        _ envp: [UnsafeMutablePointer<CChar>?]
    ) -> Int32
    func waitpid(_ pid: pid_t, _ stat_loc: UnsafeMutablePointer<Int32>?, _ options: Int32) -> pid_t
    func kill(_ pid: pid_t, _ sig: Int32) -> Int32
    func read(_ fd: Int32, _ buf: UnsafeMutableRawPointer, _ nbyte: Int) -> Int
    func poll(_ fds: UnsafeMutablePointer<pollfd>?, _ nfds: nfds_t, _ timeout: Int32) -> Int32
}

private func posixSigaction(_ sig: Int32, _ act: UnsafePointer<sigaction>?, _ oact: UnsafeMutablePointer<sigaction>?) -> Int32 {
    sigaction(sig, act, oact)
}

public struct DefaultSecuritySyscalls: SecuritySyscalls {
    public init() {}

    public func sigaction(_ sig: Int32, _ act: UnsafePointer<sigaction>?, _ oact: UnsafeMutablePointer<sigaction>?) -> Int32 {
        posixSigaction(sig, act, oact)
    }

    public func pipe(_ fds: UnsafeMutablePointer<Int32>) -> Int32 {
        Darwin.pipe(fds)
    }

    public func fcntl(_ fd: Int32, _ cmd: Int32, _ arg: Int32) -> Int32 {
        Darwin.fcntl(fd, cmd, arg)
    }

    public func close(_ fd: Int32) -> Int32 {
        Darwin.close(fd)
    }

    public func spawn(
        _ pid: UnsafeMutablePointer<pid_t>,
        _ path: String,
        _ file_actions: UnsafePointer<posix_spawn_file_actions_t?>?,
        _ attrp: UnsafePointer<posix_spawnattr_t?>?,
        _ argv: [UnsafeMutablePointer<CChar>?],
        _ envp: [UnsafeMutablePointer<CChar>?]
    ) -> Int32 {
        Darwin.posix_spawn(pid, path, file_actions, attrp, argv, envp)
    }

    public func waitpid(_ pid: pid_t, _ stat_loc: UnsafeMutablePointer<Int32>?, _ options: Int32) -> pid_t {
        Darwin.waitpid(pid, stat_loc, options)
    }

    public func kill(_ pid: pid_t, _ sig: Int32) -> Int32 {
        Darwin.kill(pid, sig)
    }

    public func read(_ fd: Int32, _ buf: UnsafeMutableRawPointer, _ nbyte: Int) -> Int {
        Darwin.read(fd, buf, nbyte)
    }

    public func poll(_ fds: UnsafeMutablePointer<pollfd>?, _ nfds: nfds_t, _ timeout: Int32) -> Int32 {
        Darwin.poll(fds, nfds, timeout)
    }
}

/// Production runner that spawns `/usr/bin/security` with native platform spawn and sole-reaper ownership.
public final class DefaultSecurityProcessRunner: SecurityProcessRunning, @unchecked Sendable {
    public enum RunnerState: Equatable, Sendable {
        case idle
        case running(pid: pid_t)
        case unresolvedChild(pid: pid_t)
    }

    private let fileManager: FileManager
    private let syscalls: SecuritySyscalls
    private let stdoutCap: Int
    private let stderrCap: Int
    private let termGrace: TimeInterval
    private let reapGrace: TimeInterval
    private let drainBudget: TimeInterval

    private let lock = NSLock()
    private var _state: RunnerState = .idle
    private var _lastSpawnedPID: pid_t?

    public var state: RunnerState {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    public var lastSpawnedPID: pid_t? {
        lock.lock()
        defer { lock.unlock() }
        return _lastSpawnedPID
    }

    public init(
        fileManager: FileManager = .default,
        syscalls: SecuritySyscalls = DefaultSecuritySyscalls(),
        stdoutCap: Int = 131_072, // 128 KiB
        stderrCap: Int = 16_384,  // 16 KiB
        termGrace: TimeInterval = 1.0,
        reapGrace: TimeInterval = 1.0,
        drainBudget: TimeInterval = 1.0
    ) {
        self.fileManager = fileManager
        self.syscalls = syscalls
        self.stdoutCap = stdoutCap
        self.stderrCap = stderrCap
        self.termGrace = termGrace
        self.reapGrace = reapGrace
        self.drainBudget = drainBudget
    }

    public func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) throws -> SecurityExecutionOutput {
        guard fileManager.fileExists(atPath: executableURL.path) else {
            throw SecurityProcessError.binaryNotFound(executableURL)
        }

        // B2: Claim running in short lock section; if not idle, return honest busy/unresolved immediately.
        lock.lock()
        switch _state {
        case .idle:
            _state = .running(pid: 0)
        case .running:
            lock.unlock()
            throw SecurityProcessError.busy
        case .unresolvedChild(let pid):
            lock.unlock()
            throw SecurityProcessError.retainedChildUnresolved(pid: pid)
        }
        lock.unlock()

        // B1: Validate process-wide SIGCHLD disposition. Fail closed if incompatible.
        var oldact = sigaction()
        guard syscalls.sigaction(SIGCHLD, nil, &oldact) == 0 else {
            lock.lock()
            _state = .idle
            lock.unlock()
            throw SecurityProcessError.incompatibleSignalDisposition("Failed to query SIGCHLD disposition: errno \(errno)")
        }

        let handlerPtr = unsafeBitCast(oldact.__sigaction_u.__sa_handler, to: Optional<UnsafeRawPointer>.self)
        let dflPtr = unsafeBitCast(SIG_DFL, to: Optional<UnsafeRawPointer>.self)
        let ignPtr = unsafeBitCast(SIG_IGN, to: Optional<UnsafeRawPointer>.self)

        if handlerPtr == ignPtr {
            lock.lock()
            _state = .idle
            lock.unlock()
            throw SecurityProcessError.incompatibleSignalDisposition("SIGCHLD handler is SIG_IGN")
        }
        if (oldact.sa_flags & SA_NOCLDWAIT) != 0 {
            lock.lock()
            _state = .idle
            lock.unlock()
            throw SecurityProcessError.incompatibleSignalDisposition("SIGCHLD has SA_NOCLDWAIT flag set")
        }
        if handlerPtr != dflPtr {
            lock.lock()
            _state = .idle
            lock.unlock()
            throw SecurityProcessError.incompatibleSignalDisposition("SIGCHLD handler is custom, not SIG_DFL")
        }

        // Monotonic deadlines computed before setup.
        let clock = ContinuousClock()
        let startTime = clock.now
        let execDeadline = startTime + .seconds(timeout)
        let teardownDeadline = execDeadline + .seconds(termGrace)
        let finalReapDeadline = teardownDeadline + .seconds(reapGrace)

        var firstCloseFailure: CloseFailure? = nil

        func safeClose(_ fd: inout Int32, stage: String) {
            let toClose = fd
            fd = -1
            if toClose >= 0 {
                let ret = syscalls.close(toClose)
                if ret != 0 {
                    let err = errno
                    if firstCloseFailure == nil {
                        firstCloseFailure = CloseFailure(stage: stage, errno: err)
                    }
                }
            }
        }

        func decorate(_ cause: SecurityProcessError) -> Error {
            if let closeErr = firstCloseFailure {
                return SecurityRunFailure(cause: cause, closeFailure: closeErr)
            }
            return cause
        }

        func decorateError(_ error: Error) -> Error {
            if let runFailure = error as? SecurityRunFailure {
                return runFailure // never doublewrap
            }
            if let closeErr = firstCloseFailure, let procErr = error as? SecurityProcessError {
                return SecurityRunFailure(cause: procErr, closeFailure: closeErr)
            }
            return error
        }

        // B3: Allocate pipes and normalize descriptors above STDERR_FILENO to avoid 0/1/2 collisions.
        var stdoutFds: [Int32] = [-1, -1]
        var stderrFds: [Int32] = [-1, -1]
        guard syscalls.pipe(&stdoutFds) == 0 else {
            let err = errno
            lock.lock()
            _state = .idle
            lock.unlock()
            throw decorate(SecurityProcessError.spawnFailed(errno: err))
        }
        guard syscalls.pipe(&stderrFds) == 0 else {
            let err = errno
            safeClose(&stdoutFds[0], stage: "pipeSetup")
            safeClose(&stdoutFds[1], stage: "pipeSetup")
            lock.lock()
            _state = .idle
            lock.unlock()
            throw decorate(SecurityProcessError.spawnFailed(errno: err))
        }

        func normalize(_ fd: inout Int32, stage: String) throws -> Int32 {
            let original = fd
            guard original >= 0 else { return -1 }
            if original > STDERR_FILENO {
                let fcntlRet = syscalls.fcntl(original, F_SETFD, FD_CLOEXEC)
                guard fcntlRet >= 0 else {
                    let err = errno
                    safeClose(&fd, stage: stage)
                    throw SecurityProcessError.spawnFailed(errno: err)
                }
                fd = -1
                return original
            }
            let newFd = syscalls.fcntl(original, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
            guard newFd >= 0 else {
                let err = errno
                safeClose(&fd, stage: stage)
                throw SecurityProcessError.spawnFailed(errno: err)
            }
            safeClose(&fd, stage: stage)
            return newFd
        }

        var stdoutReader: Int32 = -1
        var stdoutWriter: Int32 = -1
        var stderrReader: Int32 = -1
        var stderrWriter: Int32 = -1
        do {
            stdoutReader = try normalize(&stdoutFds[0], stage: "normalizeStdoutReader")
            stdoutWriter = try normalize(&stdoutFds[1], stage: "normalizeStdoutWriter")
            stderrReader = try normalize(&stderrFds[0], stage: "normalizeStderrReader")
            stderrWriter = try normalize(&stderrFds[1], stage: "normalizeStderrWriter")
        } catch {
            safeClose(&stdoutReader, stage: "normalizeCleanup")
            safeClose(&stdoutWriter, stage: "normalizeCleanup")
            safeClose(&stderrReader, stage: "normalizeCleanup")
            safeClose(&stderrWriter, stage: "normalizeCleanup")
            safeClose(&stdoutFds[0], stage: "normalizeCleanup")
            safeClose(&stdoutFds[1], stage: "normalizeCleanup")
            safeClose(&stderrFds[0], stage: "normalizeCleanup")
            safeClose(&stderrFds[1], stage: "normalizeCleanup")
            lock.lock()
            _state = .idle
            lock.unlock()
            throw decorateError(error)
        }

        // Configure O_NONBLOCK on parent reader descriptors before spawn
        let rFlags1 = syscalls.fcntl(stdoutReader, F_GETFL, 0)
        guard rFlags1 >= 0, syscalls.fcntl(stdoutReader, F_SETFL, rFlags1 | O_NONBLOCK) == 0 else {
            let err = errno
            safeClose(&stdoutReader, stage: "nonblockSetup")
            safeClose(&stdoutWriter, stage: "nonblockSetup")
            safeClose(&stderrReader, stage: "nonblockSetup")
            safeClose(&stderrWriter, stage: "nonblockSetup")
            lock.lock()
            _state = .idle
            lock.unlock()
            throw decorate(SecurityProcessError.spawnFailed(errno: err))
        }
        let rFlags2 = syscalls.fcntl(stderrReader, F_GETFL, 0)
        guard rFlags2 >= 0, syscalls.fcntl(stderrReader, F_SETFL, rFlags2 | O_NONBLOCK) == 0 else {
            let err = errno
            safeClose(&stdoutReader, stage: "nonblockSetup")
            safeClose(&stdoutWriter, stage: "nonblockSetup")
            safeClose(&stderrReader, stage: "nonblockSetup")
            safeClose(&stderrWriter, stage: "nonblockSetup")
            lock.lock()
            _state = .idle
            lock.unlock()
            throw decorate(SecurityProcessError.spawnFailed(errno: err))
        }

        var actions: posix_spawn_file_actions_t?
        let actionsInitRet = posix_spawn_file_actions_init(&actions)
        guard actionsInitRet == 0 else {
            safeClose(&stdoutReader, stage: "actionsInit")
            safeClose(&stdoutWriter, stage: "actionsInit")
            safeClose(&stderrReader, stage: "actionsInit")
            safeClose(&stderrWriter, stage: "actionsInit")
            lock.lock()
            _state = .idle
            lock.unlock()
            throw decorate(SecurityProcessError.spawnFailed(errno: actionsInitRet))
        }
        defer { posix_spawn_file_actions_destroy(&actions) }

        func checkAction(_ ret: Int32) throws {
            guard ret == 0 else {
                throw SecurityProcessError.spawnFailed(errno: ret)
            }
        }

        do {
            try checkAction(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
            try checkAction(posix_spawn_file_actions_adddup2(&actions, stdoutWriter, STDOUT_FILENO))
            try checkAction(posix_spawn_file_actions_adddup2(&actions, stderrWriter, STDERR_FILENO))
            try checkAction(posix_spawn_file_actions_addclose(&actions, stdoutReader))
            try checkAction(posix_spawn_file_actions_addclose(&actions, stderrReader))
        } catch {
            safeClose(&stdoutReader, stage: "actionsSetup")
            safeClose(&stdoutWriter, stage: "actionsSetup")
            safeClose(&stderrReader, stage: "actionsSetup")
            safeClose(&stderrWriter, stage: "actionsSetup")
            lock.lock()
            _state = .idle
            lock.unlock()
            throw decorateError(error)
        }

        var attr: posix_spawnattr_t?
        let attrInitRet = posix_spawnattr_init(&attr)
        guard attrInitRet == 0 else {
            safeClose(&stdoutReader, stage: "attrInit")
            safeClose(&stdoutWriter, stage: "attrInit")
            safeClose(&stderrReader, stage: "attrInit")
            safeClose(&stderrWriter, stage: "attrInit")
            lock.lock()
            _state = .idle
            lock.unlock()
            throw decorate(SecurityProcessError.spawnFailed(errno: attrInitRet))
        }
        defer { posix_spawnattr_destroy(&attr) }

        func checkAttr(_ ret: Int32) throws {
            guard ret == 0 else {
                throw SecurityProcessError.spawnFailed(errno: ret)
            }
        }

        let spawnFlags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        var sigdefault = sigset_t()
        sigemptyset(&sigdefault)
        sigaddset(&sigdefault, SIGTERM)
        sigaddset(&sigdefault, SIGINT)
        sigaddset(&sigdefault, SIGQUIT)
        sigaddset(&sigdefault, SIGPIPE)

        var sigmask = sigset_t()
        sigemptyset(&sigmask)

        do {
            try checkAttr(posix_spawnattr_setflags(&attr, spawnFlags))
            try checkAttr(posix_spawnattr_setsigdefault(&attr, &sigdefault))
            try checkAttr(posix_spawnattr_setsigmask(&attr, &sigmask))
        } catch {
            safeClose(&stdoutReader, stage: "attrSetup")
            safeClose(&stdoutWriter, stage: "attrSetup")
            safeClose(&stderrReader, stage: "attrSetup")
            safeClose(&stderrWriter, stage: "attrSetup")
            lock.lock()
            _state = .idle
            lock.unlock()
            throw decorateError(error)
        }

        let path = executableURL.path
        let rawArgs = [path] + arguments
        var cArgs: [UnsafeMutablePointer<CChar>?] = []
        cArgs.reserveCapacity(rawArgs.count + 1)
        var allocFailed = false
        for arg in rawArgs {
            if let ptr = strdup(arg) {
                cArgs.append(ptr)
            } else {
                allocFailed = true
                break
            }
        }
        defer { for ptr in cArgs where ptr != nil { free(ptr) } }

        var cEnv: [UnsafeMutablePointer<CChar>?] = []
        cEnv.reserveCapacity(2)
        if let envPtr = strdup("PATH=/usr/bin:/bin:/usr/sbin:/sbin") {
            cEnv.append(envPtr)
        } else {
            allocFailed = true
        }
        defer { for ptr in cEnv where ptr != nil { free(ptr) } }

        guard !allocFailed else {
            safeClose(&stdoutReader, stage: "allocSetup")
            safeClose(&stdoutWriter, stage: "allocSetup")
            safeClose(&stderrReader, stage: "allocSetup")
            safeClose(&stderrWriter, stage: "allocSetup")
            lock.lock()
            _state = .idle
            lock.unlock()
            throw decorate(SecurityProcessError.spawnFailed(errno: ENOMEM))
        }
        cArgs.append(nil)
        cEnv.append(nil)

        var childPID: pid_t = 0
        let spawnRet = syscalls.spawn(&childPID, path, &actions, &attr, cArgs, cEnv)

        // Close parent writer endpoints immediately after spawn
        safeClose(&stdoutWriter, stage: "parentWriter")
        safeClose(&stderrWriter, stage: "parentWriter")

        guard spawnRet == 0 else {
            safeClose(&stdoutReader, stage: "spawnFailed")
            safeClose(&stderrReader, stage: "spawnFailed")
            lock.lock()
            _state = .idle
            lock.unlock()
            throw decorate(SecurityProcessError.spawnFailed(errno: spawnRet))
        }

        lock.lock()
        _lastSpawnedPID = childPID
        _state = .running(pid: childPID)
        lock.unlock()

        // Helper to launch the passive background reaper upon any unresolved child retention.
        // Guarantees EINTR retry, never sends signals in background, and clears state on reap or ECHILD.
        func handoffToPassiveReaper(pid: pid_t) {
            let reaperSyscalls = self.syscalls
            DispatchQueue.global(qos: .utility).async { [weak self, pid] in
                var bgStatus: Int32 = 0
                var reaped = false
                while !reaped {
                    let r = reaperSyscalls.waitpid(pid, &bgStatus, 0)
                    if r == pid || (r == -1 && errno == ECHILD) {
                        reaped = true
                    } else if r == -1 && errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
                guard reaped, let self else { return }
                self.lock.lock()
                if case .unresolvedChild(let retained) = self._state, retained == pid {
                    self._state = .idle
                }
                self.lock.unlock()
            }
        }

        // Deadlines computed before loop
        var curTeardownDeadline = teardownDeadline
        var curFinalReapDeadline = finalReapDeadline

        var childReaped = false
        var exitStatusKnown = false
        var childExitStatus: Int32? = nil
        var childSignalStatus: Int32? = nil
        var sigtermSent = false
        var sigkillSent = false
        var executionTimedOut = false

        var stdoutEOF = false
        var stderrEOF = false
        var stdoutData = Data()
        var stderrData = Data()
        var drainDeadline: ContinuousClock.Instant? = nil
        var drainTimedOut = false

        enum PrimaryError: Equatable, Sendable {
            case outputCapExceeded(stream: String, bytes: Int)
            case outputReadFailed(stream: String, errno: Int32)
        }
        var primaryError: PrimaryError? = nil

        enum CleanupState: Equatable, Sendable {
            case pending
            case reapedClean
            case statusUnknownECHILD
            case unconfirmed(pid: pid_t)
            case waitFailed(errno: Int32, pid: pid_t)
            case signalFailed(signal: Int32, errno: Int32, pid: pid_t)
        }
        var cleanupState: CleanupState = .pending

        let bufferSize = 4096
        let readBuffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 1)
        defer { readBuffer.deallocate() }
        defer {
            safeClose(&stdoutReader, stage: "deferCleanup")
            safeClose(&stderrReader, stage: "deferCleanup")
        }

        while (!stdoutEOF || !stderrEOF) || !childReaped {
            let now = clock.now

            // 1. Monotonic absolute final reap deadline checked FIRST and independently (Q1)
            // Foreground waiting ends unconditionally; EINTR cannot extend waiting past finalReapDeadline.
            if !childReaped && now >= curFinalReapDeadline {
                if primaryError == nil {
                    executionTimedOut = true
                }
                safeClose(&stdoutReader, stage: "finalDeadline"); stdoutEOF = true
                safeClose(&stderrReader, stage: "finalDeadline"); stderrEOF = true
                lock.lock()
                _state = .unresolvedChild(pid: childPID)
                lock.unlock()
                handoffToPassiveReaper(pid: childPID)
                cleanupState = .unconfirmed(pid: childPID)
                break
            }

            if !childReaped && primaryError == nil && now >= execDeadline {
                executionTimedOut = true
            }

            // 2. Fresh waitpid MUST precede either signal (Q1)
            if !childReaped {
                var waitStatus: Int32 = 0
                let waitResult = syscalls.waitpid(childPID, &waitStatus, WNOHANG)
                if waitResult == childPID {
                    childReaped = true
                    exitStatusKnown = true
                    cleanupState = .reapedClean
                    drainDeadline = now + .seconds(drainBudget)
                    if (waitStatus & 0x7f) == 0 {
                        childExitStatus = (waitStatus >> 8) & 0xff
                    } else {
                        childSignalStatus = waitStatus & 0x7f
                    }
                    // Child reaped: NEVER signal
                } else if waitResult == -1 {
                    let err = errno
                    if err == EINTR {
                        // Transient interruption; retry on next loop iteration through bounded poll; NEVER signal
                    } else if err == ECHILD {
                        // Ownership/status lost; never signal numeric PID again
                        childReaped = true
                        exitStatusKnown = false
                        cleanupState = .statusUnknownECHILD
                        drainDeadline = now + .seconds(drainBudget)
                        // NEVER signal numeric PID
                    } else {
                        // Unexpected wait failure
                        safeClose(&stdoutReader, stage: "waitError"); stdoutEOF = true
                        safeClose(&stderrReader, stage: "waitError"); stderrEOF = true
                        lock.lock()
                        _state = .unresolvedChild(pid: childPID)
                        lock.unlock()
                        handoffToPassiveReaper(pid: childPID)
                        cleanupState = .waitFailed(errno: err, pid: childPID)
                        break
                    }
                } else if waitResult == 0 {
                    // Child confirmed RUNNING by fresh waitpid(..., WNOHANG) outcome of zero on THIS iteration!
                    // Evaluate signals ONLY here (Q1):
                    if now >= curTeardownDeadline {
                        if primaryError == nil {
                            executionTimedOut = true
                        }
                        if !sigkillSent {
                            let k = syscalls.kill(childPID, SIGKILL)
                            if k == 0 {
                                sigkillSent = true
                            } else {
                                let err = errno
                                if err != ESRCH {
                                    safeClose(&stdoutReader, stage: "signalError"); stdoutEOF = true
                                    safeClose(&stderrReader, stage: "signalError"); stderrEOF = true
                                    lock.lock()
                                    _state = .unresolvedChild(pid: childPID)
                                    lock.unlock()
                                    handoffToPassiveReaper(pid: childPID)
                                    cleanupState = .signalFailed(signal: SIGKILL, errno: err, pid: childPID)
                                    break
                                }
                            }
                        }
                    } else if now >= execDeadline || primaryError != nil {
                        if primaryError == nil && now >= execDeadline {
                            executionTimedOut = true
                        }
                        if !sigtermSent {
                            let k = syscalls.kill(childPID, SIGTERM)
                            if k == 0 {
                                sigtermSent = true
                                if primaryError != nil {
                                    // Shorten teardown deadlines so output error teardown finishes within grace
                                    let tDead = now + .seconds(termGrace)
                                    if curTeardownDeadline > tDead { curTeardownDeadline = tDead }
                                    let rDead = tDead + .seconds(reapGrace)
                                    if curFinalReapDeadline > rDead { curFinalReapDeadline = rDead }
                                }
                            } else {
                                let err = errno
                                if err != ESRCH {
                                    safeClose(&stdoutReader, stage: "signalError"); stdoutEOF = true
                                    safeClose(&stderrReader, stage: "signalError"); stderrEOF = true
                                    lock.lock()
                                    _state = .unresolvedChild(pid: childPID)
                                    lock.unlock()
                                    handoffToPassiveReaper(pid: childPID)
                                    cleanupState = .signalFailed(signal: SIGTERM, errno: err, pid: childPID)
                                    break
                                }
                            }
                        }
                    }
                }
            }

            // 3. Finite nonblocking drains with unified error handling
            if !stdoutEOF {
                let n = syscalls.read(stdoutReader, readBuffer, bufferSize)
                if n > 0 {
                    if stdoutData.count + n > stdoutCap {
                        if primaryError == nil {
                            primaryError = .outputCapExceeded(stream: "stdout", bytes: stdoutData.count + n)
                        }
                        stdoutEOF = true
                        safeClose(&stdoutReader, stage: "stdoutCap")
                    } else {
                        stdoutData.append(Data(bytes: readBuffer, count: n))
                    }
                } else if n == 0 {
                    stdoutEOF = true
                    safeClose(&stdoutReader, stage: "stdoutEOF")
                } else {
                    let err = errno
                    if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
                        // Expected nonblocking / interrupted read, retry
                    } else {
                        if primaryError == nil {
                            primaryError = .outputReadFailed(stream: "stdout", errno: err)
                        }
                        stdoutEOF = true
                        safeClose(&stdoutReader, stage: "stdoutReadError")
                    }
                }
            }

            if !stderrEOF {
                let n = syscalls.read(stderrReader, readBuffer, bufferSize)
                if n > 0 {
                    if stderrData.count + n > stderrCap {
                        if primaryError == nil {
                            primaryError = .outputCapExceeded(stream: "stderr", bytes: stderrData.count + n)
                        }
                        stderrEOF = true
                        safeClose(&stderrReader, stage: "stderrCap")
                    } else {
                        stderrData.append(Data(bytes: readBuffer, count: n))
                    }
                } else if n == 0 {
                    stderrEOF = true
                    safeClose(&stderrReader, stage: "stderrEOF")
                } else {
                    let err = errno
                    if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
                        // Expected nonblocking / interrupted read, retry
                    } else {
                        if primaryError == nil {
                            primaryError = .outputReadFailed(stream: "stderr", errno: err)
                        }
                        stderrEOF = true
                        safeClose(&stderrReader, stage: "stderrReadError")
                    }
                }
            }

            // 4. If child is reaped, check drain deadline
            if childReaped && (!stdoutEOF || !stderrEOF) {
                if let dd = drainDeadline, now >= dd {
                    safeClose(&stdoutReader, stage: "drainDeadline"); stdoutEOF = true
                    safeClose(&stderrReader, stage: "drainDeadline"); stderrEOF = true
                    drainTimedOut = true
                    break
                }
            }

            // 5. Poll or brief sleep if work remains (R8)
            if (!stdoutEOF || !stderrEOF) || !childReaped {
                var pFds: [pollfd] = []
                if !stdoutEOF && stdoutReader >= 0 {
                    pFds.append(pollfd(fd: stdoutReader, events: Int16(POLLIN), revents: 0))
                }
                if !stderrEOF && stderrReader >= 0 {
                    pFds.append(pollfd(fd: stderrReader, events: Int16(POLLIN), revents: 0))
                }
                if !pFds.isEmpty {
                    _ = syscalls.poll(&pFds, nfds_t(pFds.count), 20)
                } else if !childReaped {
                    _ = syscalls.poll(nil, 0, 20)
                }
            }
        }

        // Close any remaining reader descriptors before inspecting terminal outcome
        safeClose(&stdoutReader, stage: "postLoop")
        safeClose(&stderrReader, stage: "postLoop")

        if case .unconfirmed = cleanupState {
            // State set to .unresolvedChild in the loop
        } else if case .waitFailed = cleanupState {
            // State set to .unresolvedChild in the loop
        } else if case .signalFailed = cleanupState {
            // State set to .unresolvedChild in the loop
        } else {
            lock.lock()
            _state = .idle
            lock.unlock()
        }

        // Determine effective cleanup outcome (Q2, Q3)
        let cleanupOutcome: CleanupOutcome
        switch cleanupState {
        case .unconfirmed(let pid):
            cleanupOutcome = .unconfirmed(pid: pid)
        case .statusUnknownECHILD:
            cleanupOutcome = .statusLostECHILD
        case .waitFailed(let err, let pid):
            cleanupOutcome = .waitFailed(errno: err, unresolvedPID: pid)
        case .signalFailed(let sig, let err, let pid):
            cleanupOutcome = .signalFailed(signal: sig, errno: err, unresolvedPID: pid)
        case .pending, .reapedClean:
            if drainTimedOut {
                cleanupOutcome = .drainTimedOut
            } else {
                cleanupOutcome = .clean
            }
        }

        // 1. Primary failure takes precedence and carries cleanup outcome (Q2)
        if let primary = primaryError {
            switch primary {
            case .outputCapExceeded(let stream, let bytes):
                throw decorate(SecurityProcessError.outputCapExceeded(stream: stream, bytes: bytes, cleanup: cleanupOutcome))
            case .outputReadFailed(let stream, let err):
                throw decorate(SecurityProcessError.outputReadFailed(stream: stream, errno: err, cleanup: cleanupOutcome))
            }
        }

        // 2. Execution timeout takes precedence next and carries cleanup outcome (Q2)
        // (Do not infer execution timeout from sigtermSent, which is also sent on output failure)
        if executionTimedOut {
            throw decorate(SecurityProcessError.timedOut(deadline: timeout, cleanup: cleanupOutcome))
        }

        // 3. Drain timeout during normal execution (Q2)
        if drainTimedOut {
            throw decorate(SecurityProcessError.outputDrainTimedOut(childExited: exitStatusKnown))
        }

        // 4. Teardown or wait failures during normal execution (Q2)
        switch cleanupState {
        case .unconfirmed(let pid):
            throw decorate(SecurityProcessError.retainedChildUnresolved(pid: pid))
        case .statusUnknownECHILD:
            throw decorate(SecurityProcessError.waitFailed(errno: ECHILD))
        case .waitFailed(let err, let pid):
            throw decorate(SecurityProcessError.waitFailed(errno: err, unresolvedPID: pid))
        case .signalFailed(let sig, let err, let pid):
            throw decorate(SecurityProcessError.signalFailed(signal: sig, errno: err, unresolvedPID: pid))
        case .pending, .reapedClean:
            break
        }

        // 5. Descriptor close failure during normal execution (Q3)
        if let closeErr = firstCloseFailure {
            throw SecurityProcessError.closeFailed(stage: closeErr.stage, errno: closeErr.errno)
        }

        // 6. Confirmed exit status required for clean output (Q2)
        guard exitStatusKnown else {
            throw decorate(SecurityProcessError.waitFailed(errno: ECHILD))
        }

        let capturedStderr = String(decoding: stderrData, as: UTF8.self)
        let termination: ProcessTermination
        if let exit = childExitStatus {
            termination = .exit(exit)
        } else if let sig = childSignalStatus {
            termination = .unhandledSignal(sig)
        } else {
            throw SecurityProcessError.waitFailed(errno: ECHILD)
        }
        return SecurityExecutionOutput(
            termination: termination,
            stdoutData: stdoutData,
            stderr: capturedStderr
        )
    }
}

/// Reads Claude Code OAuth credentials by executing `/usr/bin/security find-generic-password -s "Claude Code-credentials" -w`.
public final class SecurityCLICredentialSource: ReadOnlyCredentialSource, @unchecked Sendable {
    public static let defaultExecutableURL = URL(fileURLWithPath: "/usr/bin/security")
    public static let defaultService = "Claude Code-credentials"
    public static let defaultTimeout: TimeInterval = 3.0
    public static let defaultNegativeCacheDuration: TimeInterval = 600.0 // 10 minutes

    private struct NegativeCacheEntry {
        let failure: ReadFailure
        let expiresAt: Date
    }

    private let executableURL: URL
    private let service: String
    private let timeout: TimeInterval
    private let negativeCacheDuration: TimeInterval
    private let clock: WallClock
    private let runner: SecurityProcessRunning

    private let cacheLock = NSLock()
    private var negativeCacheEntry: NegativeCacheEntry?
    private var inProgressLookup = false
    private var lookupGeneration: UInt64 = 0

    public init(
        executableURL: URL = SecurityCLICredentialSource.defaultExecutableURL,
        service: String = SecurityCLICredentialSource.defaultService,
        timeout: TimeInterval = SecurityCLICredentialSource.defaultTimeout,
        negativeCacheDuration: TimeInterval = SecurityCLICredentialSource.defaultNegativeCacheDuration,
        clock: WallClock = SystemWallClock(),
        runner: SecurityProcessRunning? = nil
    ) {
        self.executableURL = executableURL
        self.service = service
        self.timeout = timeout
        self.negativeCacheDuration = negativeCacheDuration
        self.clock = clock
        self.runner = runner ?? DefaultSecurityProcessRunner()
    }

    public func currentCredential(intent: Intent = .scheduled) throws -> ObservedAccessCredential {
        cacheLock.lock()
        if intent != .userInitiated, let entry = negativeCacheEntry {
            if clock.now < entry.expiresAt {
                let cachedFailure = entry.failure
                cacheLock.unlock()
                throw cachedFailure
            } else {
                negativeCacheEntry = nil
            }
        }

        if inProgressLookup {
            cacheLock.unlock()
            throw ReadFailure.transport("Security CLI query already in progress")
        }

        inProgressLookup = true
        lookupGeneration &+= 1
        let thisGeneration = lookupGeneration
        cacheLock.unlock()

        defer {
            cacheLock.lock()
            inProgressLookup = false
            cacheLock.unlock()
        }

        let output: SecurityExecutionOutput
        do {
            output = try runner.run(
                executableURL: executableURL,
                arguments: ["find-generic-password", "-s", service, "-w"],
                timeout: timeout
            )
        } catch let error {
            let processError: SecurityProcessError
            let closeFailure: CloseFailure?
            if let runFailure = error as? SecurityRunFailure {
                processError = runFailure.cause
                closeFailure = runFailure.closeFailure
            } else if let pe = error as? SecurityProcessError {
                processError = pe
                closeFailure = nil
            } else {
                let failure = ReadFailure.transport("Keychain security CLI execution failed: \(error)")
                recordNegativeCacheIfNeeded(failure, processError: nil, generation: thisGeneration)
                throw failure
            }

            let failure: ReadFailure
            switch processError {
            case .binaryNotFound:
                failure = .unavailable(.providerBinaryMissing)
            case .spawnFailed(let err):
                failure = .unavailable(.providerSpawnFailed("spawn failed with errno \(err)"))
            case .incompatibleSignalDisposition(let msg):
                failure = .transport("Incompatible signal disposition: \(msg)")
            case .busy:
                failure = .transport("Security CLI runner is busy")
            case .retainedChildUnresolved(let pid):
                failure = .transport("Security CLI runner has unresolved child (pid \(pid))")
            case .timedOut(let deadline, let cleanup):
                let detail: String
                switch cleanup {
                case .clean:
                    detail = "Keychain security CLI timed out after \(deadline)s and was reaped"
                case .unconfirmed(let pid):
                    detail = "Keychain security CLI timed out after \(deadline)s; child unreaped (pid \(pid))"
                case .drainTimedOut:
                    detail = "Keychain security CLI timed out after \(deadline)s; output drain timed out"
                case .statusLostECHILD:
                    detail = "Keychain security CLI timed out after \(deadline)s; child status unknown (ECHILD)"
                case .waitFailed(let err, let pid):
                    detail = "Keychain security CLI timed out after \(deadline)s; waitpid failed errno \(err) (pid \(pid))"
                case .signalFailed(let sig, let err, let pid):
                    detail = "Keychain security CLI timed out after \(deadline)s; signal \(sig) failed errno \(err) (pid \(pid))"
                case .closeFailed(let stage, let err):
                    detail = "Keychain security CLI timed out after \(deadline)s; close failed at \(stage) errno \(err)"
                }
                failure = .transport(detail)
            case .outputCapExceeded(let stream, let bytes, let cleanup):
                let detail: String
                switch cleanup {
                case .clean:
                    detail = "Security CLI \(stream) cap exceeded (\(bytes) bytes)"
                case .unconfirmed(let pid):
                    detail = "Security CLI \(stream) cap exceeded (\(bytes) bytes); child unreaped (pid \(pid))"
                case .drainTimedOut:
                    detail = "Security CLI \(stream) cap exceeded (\(bytes) bytes); output drain timed out"
                case .statusLostECHILD:
                    detail = "Security CLI \(stream) cap exceeded (\(bytes) bytes); child status unknown (ECHILD)"
                case .waitFailed(let err, let pid):
                    detail = "Security CLI \(stream) cap exceeded (\(bytes) bytes); waitpid failed errno \(err) (pid \(pid))"
                case .signalFailed(let sig, let err, let pid):
                    detail = "Security CLI \(stream) cap exceeded (\(bytes) bytes); signal \(sig) failed errno \(err) (pid \(pid))"
                case .closeFailed(let stage, let err):
                    detail = "Security CLI \(stream) cap exceeded (\(bytes) bytes); close failed at \(stage) errno \(err)"
                }
                failure = .invalidPayload(detail)
            case .outputReadFailed(let stream, let err, let cleanup):
                let detail: String
                switch cleanup {
                case .clean:
                    detail = "Security CLI \(stream) read failed with errno \(err)"
                case .unconfirmed(let pid):
                    detail = "Security CLI \(stream) read failed with errno \(err); child unreaped (pid \(pid))"
                case .drainTimedOut:
                    detail = "Security CLI \(stream) read failed with errno \(err); output drain timed out"
                case .statusLostECHILD:
                    detail = "Security CLI \(stream) read failed with errno \(err); child status unknown (ECHILD)"
                case .waitFailed(let werr, let pid):
                    detail = "Security CLI \(stream) read failed with errno \(err); waitpid failed errno \(werr) (pid \(pid))"
                case .signalFailed(let sig, let serr, let pid):
                    detail = "Security CLI \(stream) read failed with errno \(err); signal \(sig) failed errno \(serr) (pid \(pid))"
                case .closeFailed(let stage, let cerr):
                    detail = "Security CLI \(stream) read failed with errno \(err); close failed at \(stage) errno \(cerr)"
                }
                failure = .transport(detail)
            case .outputDrainTimedOut(let childExited):
                failure = .transport("Security CLI output drain timed out (childExited: \(childExited))")
            case .waitFailed(let err, let unresolvedPID):
                if let pid = unresolvedPID {
                    failure = .transport("Security CLI waitpid failed with errno \(err); child unreaped (pid \(pid))")
                } else {
                    failure = .transport("Security CLI waitpid failed with errno \(err)")
                }
            case .signalFailed(let sig, let err, let unresolvedPID):
                if let pid = unresolvedPID {
                    failure = .transport("Security CLI signal \(sig) failed with errno \(err); child unreaped (pid \(pid))")
                } else {
                    failure = .transport("Security CLI signal \(sig) failed with errno \(err)")
                }
            case .closeFailed(let stage, let err):
                failure = .transport("Security CLI descriptor close failed at \(stage) with errno \(err)")
            }

            let finalFailure: ReadFailure
            if let close = closeFailure {
                switch failure {
                case .transport(let msg):
                    finalFailure = .transport("\(msg); \(close)")
                case .invalidPayload(let msg):
                    finalFailure = .invalidPayload("\(msg); \(close)")
                case .unavailable(let reason):
                    if case .providerSpawnFailed(let msg) = reason {
                        finalFailure = .unavailable(.providerSpawnFailed("\(msg); \(close)"))
                    } else {
                        finalFailure = failure
                    }
                default:
                    finalFailure = failure
                }
            } else {
                finalFailure = failure
            }

            recordNegativeCacheIfNeeded(finalFailure, processError: processError, generation: thisGeneration)
            throw finalFailure
        }

        switch output.termination {
        case .exit(0):
            break
        case .exit(44):
            // Exit 44: item not found in keychain / search failure ambiguity.
            // Deliberately NOT negatively cached so fresh writes are read immediately.
            throw ReadFailure.unavailable(.credentialUnreadable)
        case .exit(45):
            // Exit 45: Keychain access denied (e.g. ACL refusal or system policy; does not assert human interaction).
            let failure = ReadFailure.unavailable(.authorizationDeclined)
            recordNegativeCacheIfNeeded(failure, processError: nil, generation: thisGeneration)
            throw failure
        case .exit(let code):
            // Other non-zero exit: sanitized by exit code only; NO raw stderr in diagnostics.
            let failure = ReadFailure.transport("Keychain security CLI failed with exit code \(code)")
            recordNegativeCacheIfNeeded(failure, processError: nil, generation: thisGeneration)
            throw failure
        case .unhandledSignal(let sig):
            // Natural signal termination kept distinct from normal exit status.
            let failure = ReadFailure.transport("Keychain security CLI terminated by signal \(sig)")
            recordNegativeCacheIfNeeded(failure, processError: nil, generation: thisGeneration)
            throw failure
        }

        guard !output.stdoutData.isEmpty else {
            throw ReadFailure.invalidPayload("Keychain security CLI returned empty output")
        }

        guard let rawString = String(data: output.stdoutData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !rawString.isEmpty else {
            throw ReadFailure.unsupportedPayload("Keychain security CLI output could not be decoded as UTF-8")
        }

        let jsonData: Data
        if rawString.hasPrefix("{") {
            guard let data = rawString.data(using: .utf8) else {
                throw ReadFailure.invalidPayload("Keychain security CLI output could not be converted to UTF-8 data")
            }
            jsonData = data
        } else if let decodedHex = Self.decodeHex(rawString) {
            jsonData = decodedHex
        } else {
            throw ReadFailure.unsupportedPayload("Keychain security CLI returned undecodable non-JSON output")
        }

        // Shared JSON decoder in KeychainReadOnlyCredentialSource
        let cred = try KeychainReadOnlyCredentialSource.credential(fromKeychainPayload: jsonData)

        clearNegativeCache(generation: thisGeneration)
        return cred
    }

    public static func decodeHex(_ hexString: String) -> Data? {
        var str = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        if str.hasPrefix("0x") || str.hasPrefix("0X") {
            str = String(str.dropFirst(2))
        }
        guard !str.isEmpty, str.count % 2 == 0 else { return nil }

        var data = Data(capacity: str.count / 2)
        var index = str.startIndex
        while index < str.endIndex {
            let nextIndex = str.index(index, offsetBy: 2)
            let byteStr = str[index..<nextIndex]
            guard let byte = UInt8(byteStr, radix: 16) else {
                return nil
            }
            data.append(byte)
            index = nextIndex
        }
        return data
    }

    private func shouldCacheNegatively(_ failure: ReadFailure, processError: SecurityProcessError? = nil) -> Bool {
        if case .timedOut = processError {
            return true
        }
        switch failure {
        case .unavailable(.authorizationDeclined):
            return true
        case .unavailable(.providerBinaryMissing):
            return true
        default:
            return false
        }
    }

    private func recordNegativeCacheIfNeeded(_ failure: ReadFailure, processError: SecurityProcessError?, generation: UInt64) {
        guard shouldCacheNegatively(failure, processError: processError) else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard lookupGeneration == generation else { return }
        let expiresAt = clock.now.addingTimeInterval(negativeCacheDuration)
        negativeCacheEntry = NegativeCacheEntry(failure: failure, expiresAt: expiresAt)
    }

    public func invalidateNegativeCache() {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        negativeCacheEntry = nil
    }

    private func clearNegativeCache(generation: UInt64) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard lookupGeneration == generation else { return }
        negativeCacheEntry = nil
    }
}
