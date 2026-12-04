import Foundation
import UsageBarDomain

public struct AgyLaunchRequest: Sendable {
    public let executable: URL
    public let arguments: [String]
    public let csrfToken: SecretString?

    public init(executable: URL, arguments: [String] = [], csrfToken: SecretString? = nil) {
        self.executable = executable.resolvingSymlinksInPath()
        self.arguments = arguments
        self.csrfToken = csrfToken
    }
}

/// Manages the lifecycle and exclusive closure of the PTY master file descriptor for a launched child.
///
/// Conforms to `@unchecked Sendable` because all internal mutable state (`isClosed`) and descriptor
/// operations are guarded by `lock: NSLock`.
///
/// Lifecycle & Concurrency Invariants:
/// 1. Sole Close Authority: Within production code, this class is the exclusive authority for closing
///    `_masterFD`. Construction is internal to `UsageBarRuntime` (instantiated solely downstream of
///    successful, non-blocking descriptor configuration in `AgyProcessLauncher.launch`), and the raw
///    descriptor integer never escapes as a public property.
/// 2. Atomic & Idempotent Close: `closeMaster()` acquires `lock`, checks `isClosed`, sets `isClosed = true`,
///    and invokes `close(_masterFD)` at most once across the lifetime of the object. Subsequent calls
///    from `drain()`, explicit supervisor cleanup, or `deinit` are safe no-ops. Returns the `errno` on
///    `close()` failure; this errno is surfaced by `closeMaster()` and carried out of `drain()` via
///    `AgyDrainResult` so callers (such as `AgyChildSupervisor`) can report unreleased descriptors via
///    `onCleanupFailure`. Only the last-resort `deinit` fallback discards the errno.
/// 3. Recycled Descriptor Protection: Because the descriptor is closed at most once through this owner,
///    a file descriptor number subsequently reused by the kernel (e.g. for sockets or log files)
///    cannot be inadvertently closed by a secondary cleanup or deinit (EBADF / recycled FD hazard).
/// 4. Atomic Check-and-Read (No Read After Close): Every `read()` on `_masterFD` is issued inside
///    `drain()` while `lock` is held, in the same critical section that checked `!isClosed`. Check and read
///    are atomic against `closeMaster()`, which sets `isClosed = true` and closes the descriptor under
///    that same lock. A concurrent `closeMaster()` waits for at most one non-blocking `read()` syscall.
///    After `closeMaster()` has run, no subsequent read can ever be issued on `_masterFD` or any
///    recycled descriptor occupying the same slot.
public final class AgyLaunchedChild: @unchecked Sendable {
    public enum AgyDrainTermination: Sendable, Equatable {
        case eof
        case hangup             // PTY slave closed (EIO on macOS)
        case cancelled          // Task.isCancelled or closed before drain
        case abnormal(errno: Int32)
    }

    public struct AgyDrainResult: Sendable, Equatable {
        public let termination: AgyDrainTermination
        public let closeErrno: Int32?

        public init(termination: AgyDrainTermination, closeErrno: Int32? = nil) {
            self.termination = termination
            self.closeErrno = closeErrno
        }
    }

    typealias ReadFn = @Sendable (Int32, UnsafeMutableRawPointer, Int) -> Int
    typealias CloseFn = @Sendable (Int32) -> Int32
    typealias ErrnoProvider = @Sendable () -> Int32

    public let handle: ProcessHandle
    public let csrfToken: SecretString?
    /// Set when the parent's relinquishing close of the PTY slave failed. When non-nil, the descriptor's
    /// state is indeterminate; EOF or hangup may not propagate to the master, so coordinated cancellation
    /// from the supervisor may be required. Internal rather than public because only the in-module
    /// supervisor reports it.
    let slaveCloseErrno: Int32?
    private let _masterFD: Int32
    private var isClosed = false
    private let lock = NSLock()
    private let readFn: ReadFn
    private let closeFn: CloseFn
    private let errnoProvider: ErrnoProvider

    init(
        handle: ProcessHandle,
        masterFD: Int32,
        slaveCloseErrno: Int32? = nil,
        csrfToken: SecretString? = nil,
        readFn: @escaping ReadFn = { fd, buf, count in Darwin.read(fd, buf, count) },
        closeFn: @escaping CloseFn = { fd in Darwin.close(fd) },
        errnoProvider: @escaping ErrnoProvider = { errno }
    ) {
        self.handle = handle
        self.csrfToken = csrfToken
        self.slaveCloseErrno = slaveCloseErrno
        self._masterFD = masterFD
        self.readFn = readFn
        self.closeFn = closeFn
        self.errnoProvider = errnoProvider
    }

    /// Drains output from the PTY master until EOF, hangup, an unrecoverable error, or cancellation.
    /// Closes the descriptor on every path **except** cancellation, where closing is left to the
    /// teardown coordinator so that a failing `close()` is reported rather than swallowed.
    /// On non-cancelled terminal paths, returns both the terminal read cause and any close `errno`
    /// in `AgyDrainResult` so the supervisor can report close failures.
    /// Operates directly on the owned descriptor without exposing the raw integer.
    /// Holding lock across read() guarantees no read can occur after closeMaster() has been called.
    ///
    /// Retries immediately on EINTR without sleeping; retries on EAGAIN/EWOULDBLOCK after a 50 ms sleep.
    /// Returns the terminal reason and close outcome so callers (e.g. AgyChildSupervisor) can distinguish
    /// normal EOF/hangup from abnormal failures (such as EBADF) and report failed descriptor releases.
    @discardableResult
    public func drain() -> AgyDrainResult {
        var buf = [UInt8](repeating: 0, count: 4096)
        let termination: AgyDrainTermination
        while true {
            if Task.isCancelled {
                termination = .cancelled
                break
            }

            let bytesRead: Int
            let err: Int32

            lock.lock()
            if isClosed {
                lock.unlock()
                return AgyDrainResult(termination: .cancelled, closeErrno: nil)
            }
            bytesRead = readFn(_masterFD, &buf, buf.count)
            err = errnoProvider()
            lock.unlock()

            if bytesRead <= 0 {
                if bytesRead < 0 {
                    if err == EINTR {
                        // Interrupted by signal: retry immediately without sleeping
                        continue
                    }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        // No data available yet on non-blocking descriptor
                        usleep(50_000)
                        continue
                    }
                    if err == EIO {
                        // An ordinary child exit under this launcher's PTY shape is measured to deliver
                        // 0 bytes (EOF) — see durable capture in `scratch/captures/pty-eof-probe-2026-09-04.md`.
                        // As code policy, `drain()` additionally accepts EIO and classifies it as .hangup
                        // rather than .abnormal(errno:), so that if a hangup does surface as EIO it is not
                        // reported as an abnormal failure.
                        termination = .hangup
                        break
                    }
                    // Abnormal read error (e.g. EBADF, EINVAL)
                    termination = .abnormal(errno: err)
                    break
                } else {
                    // True EOF (0 bytes transferred)
                    termination = .eof
                    break
                }
            }
        }
        if Task.isCancelled {
            // Close authority stays with the teardown coordinator (`terminateActiveChildLocked` or
            // `discardLaunchedChild`), which reports a failing close through `onCleanupFailure`.
            // Closing here would set `isClosed` first and silently swallow that errno.
            // Return the cause the loop actually recorded, not a hardcoded `.cancelled`: the loop may
            // have already broken on `.abnormal(EBADF)` — a broken invariant — with cancellation
            // arriving only afterwards, and that is the one cause worth not losing.
            return AgyDrainResult(termination: termination, closeErrno: nil)
        }
        let closeErr = closeMaster()
        return AgyDrainResult(termination: termination, closeErrno: closeErr)
    }

    /// Closes the PTY master descriptor idempotently under lock.
    /// Returns errno if close() fails, or nil on success or if already closed.
    @discardableResult
    public func closeMaster() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return nil }
        isClosed = true
        if closeFn(_masterFD) != 0 {
            return errnoProvider()
        }
        return nil
    }

    deinit {
        closeMaster()
    }
}

public protocol AgyProcessLaunching: Sendable {
    func launch(
        request: AgyLaunchRequest,
        resolver: AgyBinaryResolver,
        processEnumerator: any ProcessEnumerator
    ) throws -> AgyLaunchedChild
}

/// Permitted production component for spawning the Antigravity child process.
///
/// Spawns `agy` attached to a PTY master/slave pair with exactly one argument pair,
/// `--csrf_token <nonce>`, where the nonce is generated per child by `AgyChildSupervisor`.
/// Caller-supplied arguments are rejected: subcommands open billable sessions (v9 Decision 1,
/// measured 2026-08-22 against the pre-1.2.2 binary with empty argv). The flag form was measured
/// 2026-09-12 against inode 42266212 (agy 1.2.2): tokenless requests answer 401 `missing CSRF
/// token`; the two-element form passes the interceptor and, after the cold 500, strict-decodes to
/// four windows. See `docs/superpowers/plans/2026-09-12-agy-owned-csrf.md`.
/// Validates that the requested executable strictly matches the canonical output of `AgyBinaryResolver`.
public final class AgyProcessLauncher: AgyProcessLaunching, Sendable {
    public typealias PTYOpener = @Sendable (UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32
    public typealias ErrnoProvider = @Sendable () -> Int32
    public typealias FcntlFn = @Sendable (Int32, Int32, Int32) -> Int32
    public typealias CloseFn = @Sendable (Int32) -> Int32

    private let ptyOpener: PTYOpener
    private let errnoProvider: ErrnoProvider
    private let fcntlFn: FcntlFn
    private let closeFn: CloseFn

    public init(
        ptyOpener: @escaping PTYOpener = { master, slave in openpty(master, slave, nil, nil, nil) },
        errnoProvider: @escaping ErrnoProvider = { errno },
        fcntlFn: @escaping FcntlFn = { fd, cmd, arg in fcntl(fd, cmd, arg) },
        closeFn: @escaping CloseFn = { fd in Darwin.close(fd) }
    ) {
        self.ptyOpener = ptyOpener
        self.errnoProvider = errnoProvider
        self.fcntlFn = fcntlFn
        self.closeFn = closeFn
    }

    static func isValidCsrfNonce(_ nonce: String) -> Bool {
        guard nonce.utf8.count == 64 else { return false }
        return nonce.utf8.allSatisfy { byte in
            (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte)
        }
    }

    public func launch(
        request: AgyLaunchRequest,
        resolver: AgyBinaryResolver,
        processEnumerator: any ProcessEnumerator
    ) throws -> AgyLaunchedChild {
        // Reject caller-supplied arguments: the only argv this launcher ever builds is the CSRF pair below,
        // so anything in `request.arguments` is a subcommand or flag we did not measure.
        // Classified as .unavailable(.providerSpawnFailed) rather than .transport so that
        // configuration faults receive normal cadence instead of exponential retry backoff.
        guard request.arguments.isEmpty else {
            throw ReadFailure.unavailable(.providerSpawnFailed("Antigravity spawn failed: non-empty arguments rejected"))
        }

        let nonce = request.csrfToken?.reveal()
        if let nonce {
            guard Self.isValidCsrfNonce(nonce) else {
                throw ReadFailure.unavailable(.providerSpawnFailed("Antigravity spawn failed: invalid CSRF token"))
            }
        }

        // Validate executable strictly matches the canonical resolver output.
        // Prevents execution of untrusted or unexpected binaries if resolution drifted.
        let resolvedURL = try resolver.resolve()
        guard request.executable == resolvedURL else {
            throw ReadFailure.unavailable(.providerSpawnFailed("Antigravity spawn failed: executable path mismatch with resolver"))
        }

        var env = ProcessInfo.processInfo.environment
        if env["HOME"] == nil {
            env["HOME"] = NSHomeDirectory()
        }
        if env["TMPDIR"] == nil {
            env["TMPDIR"] = NSTemporaryDirectory()
        }
        if env["PATH"] == nil {
            env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
        }

        var masterFD: Int32 = 0
        var slaveFD: Int32 = 0
        guard ptyOpener(&masterFD, &slaveFD) == 0 else {
            let err = errnoProvider()
            throw ReadFailure.unavailable(.providerSpawnFailed("Antigravity spawn failed: openpty failed with errno \(err)"))
        }

        // Make master non-blocking for background drain operations.
        // Prevents worker thread deadlocks if the child process halts output without closing,
        // and enables holding lock across non-blocking read() in drain() without deadlocking closeMaster().
        let flags = fcntlFn(masterFD, F_GETFL, 0)
        guard flags >= 0 else {
            let err = errnoProvider()
            var cleanupFailures: [String] = []
            if closeFn(slaveFD) != 0 {
                cleanupFailures.append("close(slaveFD: \(slaveFD)) failed with errno \(errnoProvider())")
            }
            if closeFn(masterFD) != 0 {
                cleanupFailures.append("close(masterFD: \(masterFD)) failed with errno \(errnoProvider())")
            }
            let cleanupSuffix = cleanupFailures.isEmpty ? "" : "; cleanup failures: " + cleanupFailures.joined(separator: ", ")
            throw ReadFailure.unavailable(.providerSpawnFailed("Antigravity spawn failed: fcntl F_GETFL failed with errno \(err)\(cleanupSuffix)"))
        }

        guard fcntlFn(masterFD, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            let err = errnoProvider()
            var cleanupFailures: [String] = []
            if closeFn(slaveFD) != 0 {
                cleanupFailures.append("close(slaveFD: \(slaveFD)) failed with errno \(errnoProvider())")
            }
            if closeFn(masterFD) != 0 {
                cleanupFailures.append("close(masterFD: \(masterFD)) failed with errno \(errnoProvider())")
            }
            let cleanupSuffix = cleanupFailures.isEmpty ? "" : "; cleanup failures: " + cleanupFailures.joined(separator: ", ")
            throw ReadFailure.unavailable(.providerSpawnFailed("Antigravity spawn failed: fcntl F_SETFL failed with errno \(err)\(cleanupSuffix)"))
        }

        let process = Process()
        process.executableURL = request.executable
        if let nonce {
            process.arguments = ["--csrf_token", nonce]
        } else {
            process.arguments = []
        }
        process.environment = env

        let slaveHandle = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: false)
        process.standardInput = slaveHandle
        process.standardOutput = slaveHandle
        process.standardError = slaveHandle

        do {
            try process.run()
        } catch {
            var cleanupFailures: [String] = []
            if closeFn(slaveFD) != 0 {
                cleanupFailures.append("close(slaveFD: \(slaveFD)) failed with errno \(errnoProvider())")
            }
            if closeFn(masterFD) != 0 {
                cleanupFailures.append("close(masterFD: \(masterFD)) failed with errno \(errnoProvider())")
            }
            let cleanupSuffix = cleanupFailures.isEmpty ? "" : "; cleanup failures: " + cleanupFailures.joined(separator: ", ")
            throw ReadFailure.unavailable(.providerSpawnFailed("Antigravity spawn failed: process execution failed: \(error)\(cleanupSuffix)"))
        }

        // Relinquish parent ownership of the slave descriptor so EOF propagates to the
        // master descriptor once the child terminates. If close() fails, do not abort
        // launch: the child process is live and must remain owned and recorded by the supervisor
        // so it can be tracked and terminated at teardown. The descriptor state is indeterminate;
        // the failure is carried out on AgyLaunchedChild for the supervisor to report via onCleanupFailure.
        var slaveCloseErrno: Int32? = nil
        if closeFn(slaveFD) != 0 {
            slaveCloseErrno = errnoProvider()
        }

        let pid = process.processIdentifier

        // Establish exact process identity immediately after launch while retaining descriptor ownership.
        // Returning bare PID without verified handle is forbidden because cleanup cannot prove
        // identity against recycled PIDs without startTimeMicros.
        let matching: [ProcessHandle]
        do {
            matching = try processEnumerator.processes(matchingExecutable: request.executable.path)
        } catch {
            let leak = AgyProcessLauncher.recordUnusableChildState(process)
            var cleanupFailures: [String] = []
            if let slaveErr = slaveCloseErrno {
                cleanupFailures.append("close(slaveFD: \(slaveFD)) failed with errno \(slaveErr)")
            }
            if closeFn(masterFD) != 0 {
                cleanupFailures.append("close(masterFD: \(masterFD)) failed with errno \(errnoProvider())")
            }
            let cleanupSuffix = cleanupFailures.isEmpty ? "" : "; cleanup failures: " + cleanupFailures.joined(separator: ", ")
            throw ReadFailure.transport(
                "Antigravity process inspection failed: \(error)"
                    + (leak.map { "; \($0)" } ?? "")
                    + cleanupSuffix
            )
        }

        guard let handle = matching.first(where: { $0.pid == pid }) else {
            let leak = AgyProcessLauncher.recordUnusableChildState(process)
            var cleanupFailures: [String] = []
            if let slaveErr = slaveCloseErrno {
                cleanupFailures.append("close(slaveFD: \(slaveFD)) failed with errno \(slaveErr)")
            }
            if closeFn(masterFD) != 0 {
                cleanupFailures.append("close(masterFD: \(masterFD)) failed with errno \(errnoProvider())")
            }
            let cleanupSuffix = cleanupFailures.isEmpty ? "" : "; cleanup failures: " + cleanupFailures.joined(separator: ", ")
            throw ReadFailure.unavailable(.providerSpawnFailed(
                "Antigravity spawn failed: launched process with PID \(pid) not found"
                    + (leak.map { "; \($0)" } ?? "")
                    + cleanupSuffix
            ))
        }

        return AgyLaunchedChild(
            handle: handle,
            masterFD: masterFD,
            slaveCloseErrno: slaveCloseErrno,
            csrfToken: request.csrfToken,
            closeFn: closeFn,
            errnoProvider: errnoProvider
        )
    }

    /// Documents the state of an unusable child without signalling it.
    ///
    /// The two callers above have launched a child but failed to establish its exact
    /// `ProcessHandle` identity. In that state, sending any signal—including `process.terminate()`
    /// (which Foundation implements as `kill(-storedPID, SIGTERM)`) or raw `SIGKILL`—is unsafe
    /// because Foundation may already have reaped the child and the PID or process group number
    /// could be recycled by the operating system for an unrelated process.
    ///
    /// Therefore, no signal is sent. The caller immediately closes the owned PTY master descriptor
    /// to deliver EOF to the child. Liveness is not re-observed after the close, so final state
    /// remains unknown. If Foundation's `isRunning` indicates the child has already exited before
    /// recording, we call `waitUntilExit()` so Foundation cleans up its internal task state and return nil.
    static func recordUnusableChildState(_ process: Process) -> String? {
        guard process.isRunning else {
            process.waitUntilExit()
            return nil
        }

        let pid = process.processIdentifier
        return "no signal was sent because identity could not be established; "
            + "closure of owned PTY master was attempted; "
            + "child PID \(pid) was observed running before close and its final state is unknown"
    }
}
