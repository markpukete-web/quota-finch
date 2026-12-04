import Darwin
import Foundation
import XCTest
import UsageBarDomain
import UsageBarProviders
@testable import UsageBarRuntime

/// Actual native spawn/pipe/wait coverage. The only launched programs are the compiler and
/// this temporary synthetic helper; no provider executable or credential arguments are used.
final class SecurityRunnerNativeTests: XCTestCase {
    private var directory: URL!
    private var helper: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("usage-native-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        helper = directory.appendingPathComponent("fixture")
        let source = directory.appendingPathComponent("fixture.c")
        try Self.fixture.write(to: source, atomically: true, encoding: .utf8)
        let object = directory.appendingPathComponent("fixture.o")
        // Explicit object path avoids clang's implicit /tmp object under the managed sandbox.
        for arguments in [["-x", "c", "-c", source.path, "-o", object.path], [object.path, "-o", helper.path]] {
            let output = try DefaultSecurityProcessRunner().run(executableURL: URL(fileURLWithPath: "/usr/bin/clang"),
                                                               arguments: arguments, timeout: 15)
            XCTAssertEqual(output.termination, .exit(0), output.stderr)
            guard output.termination == .exit(0) else { throw NSError(domain: "FixtureCompile", code: 1) }
        }
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // Each blocking mode has its own SIGALRM lifetime, independent of runner timeout/escalation.
    // The descendant also arms its own alarm because fork does not inherit an alarm countdown.
    private static let fixture = #"""
    #include <unistd.h>
    #include <signal.h>
    #include <string.h>
    #include <stdlib.h>
    #include <fcntl.h>
    static void bytes(int fd, int count, char value) {
        char block[4096]; memset(block, value, sizeof(block));
        while (count > 0) { int n = count < sizeof(block) ? count : sizeof(block);
            ssize_t w = write(fd, block, n); if (w <= 0) _exit(91); count -= w; }
    }
    int main(int argc, char **argv) {
        alarm(4);
        if (argc < 2) return 90;
        if (!strcmp(argv[1], "dual")) { write(1,"out",3); write(2,"err",3); return 7; }
        if (!strcmp(argv[1], "invalid-stderr")) {
            const char lit[] = "{\"kind\":\"success\",\"v\":2,\"windows\":[{\"id\":\"claude.five-hour\",\"reset_unix_seconds\":1770000000,\"used\":46}]}\n";
            write(1, lit, sizeof(lit) - 1);
            unsigned char bad = 0xFF;
            write(2, &bad, 1);
            return 0;
        }
        if (!strcmp(argv[1], "large")) { bytes(1,262144,'A'); bytes(2,32768,'B'); return 0; }
        if (!strcmp(argv[1], "cap")) { bytes(1,262144,'C'); return 0; }
        if (!strcmp(argv[1], "ignore")) {
            signal(SIGTERM, SIG_IGN); write(1,"READY\n",6); for (;;) pause();
        }
        if (!strcmp(argv[1], "read-error")) { write(1,"READY\n",6); for (;;) pause(); }
        if (!strcmp(argv[1], "holder") && argc == 3) {
            int ready[2]; if (pipe(ready)) return 92;
            pid_t child = fork(); if (child < 0) return 93;
            if (child == 0) {
                alarm(3); close(ready[0]); write(ready[1],"R",1); close(ready[1]);
                usleep(600000); close(1); close(2);
                int done = open(argv[2], O_WRONLY|O_CREAT|O_TRUNC, 0600);
                if (done >= 0) { write(done,"done",4); close(done); } _exit(0);
            }
            close(ready[1]); char c; if (read(ready[0],&c,1) != 1) return 94;
            close(ready[0]); return 0;
        }
        return 95;
    }
    """#

    /// Records exactly the calls made by the runner. It never adds a signal/wait or checks a
    /// raw PID for existence. All accesses are locked because passive reap may be asynchronous.
    private final class RecordingSyscalls: SecuritySyscalls, @unchecked Sendable {
        private let native = DefaultSecuritySyscalls()
        private let lock = NSLock()
        private var readyFD: Int32?
        private var signalRecords: [(Int32, Bool)] = []
        private var statuses: [Int32] = []
        private var didInjectReadError = false
        let injectReadError: Bool
        init(injectReadError: Bool = false) { self.injectReadError = injectReadError }
        var signals: [(Int32, Bool)] { lock.lock(); defer { lock.unlock() }; return signalRecords }
        var reapedStatuses: [Int32] { lock.lock(); defer { lock.unlock() }; return statuses }
        func sigaction(_ s: Int32, _ a: UnsafePointer<sigaction>?, _ o: UnsafeMutablePointer<sigaction>?) -> Int32 { native.sigaction(s,a,o) }
        func pipe(_ f: UnsafeMutablePointer<Int32>) -> Int32 { native.pipe(f) }
        func fcntl(_ f: Int32, _ c: Int32, _ a: Int32) -> Int32 { native.fcntl(f,c,a) }
        func close(_ f: Int32) -> Int32 { native.close(f) }
        func spawn(_ p: UnsafeMutablePointer<pid_t>, _ path: String, _ a: UnsafePointer<posix_spawn_file_actions_t?>?, _ t: UnsafePointer<posix_spawnattr_t?>?, _ argv: [UnsafeMutablePointer<CChar>?], _ env: [UnsafeMutablePointer<CChar>?]) -> Int32 { native.spawn(p,path,a,t,argv,env) }
        func waitpid(_ p: pid_t, _ s: UnsafeMutablePointer<Int32>?, _ o: Int32) -> pid_t {
            let result = native.waitpid(p,s,o)
            if result == p, let s { lock.lock(); statuses.append(s.pointee); lock.unlock() }
            return result
        }
        func kill(_ p: pid_t, _ s: Int32) -> Int32 {
            lock.lock(); signalRecords.append((s, readyFD != nil)); lock.unlock()
            return native.kill(p,s)
        }
        func read(_ f: Int32, _ b: UnsafeMutableRawPointer, _ n: Int) -> Int {
            lock.lock()
            let inject = injectReadError && readyFD == f && !didInjectReadError
            if inject { didInjectReadError = true }
            lock.unlock()
            if inject { errno = EIO; return -1 }
            let result = native.read(f,b,n)
            if result > 0, Data(bytes: b, count: result) == Data("READY\n".utf8) {
                lock.lock(); readyFD = f; lock.unlock()
            }
            return result
        }
        func poll(_ f: UnsafeMutablePointer<pollfd>?, _ n: nfds_t, _ t: Int32) -> Int32 { native.poll(f,n,t) }
    }

    func testNativeStatusAndBothPipes() throws {
        let output = try DefaultSecurityProcessRunner().run(executableURL: helper, arguments: ["dual"], timeout: 2)
        XCTAssertEqual(output.termination, .exit(7))
        XCTAssertEqual(output.stdoutData, Data("out".utf8))
        XCTAssertEqual(output.stderr, "err")
    }

    func testNativeOutputLargerThanPipeCapacityCompletes() throws {
        let runner = DefaultSecurityProcessRunner(stdoutCap: 524288, stderrCap: 65536)
        let start = ContinuousClock.now
        let output = try runner.run(executableURL: helper, arguments: ["large"], timeout: 2)
        XCTAssertEqual(output.termination, .exit(0))
        XCTAssertEqual(output.stdoutData, Data(repeating: 65, count: 262144))
        XCTAssertEqual(output.stderr, String(repeating: "B", count: 32768))
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
    }

    func testNativeOutputCapReapsChild() throws {
        let calls = RecordingSyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: calls, stdoutCap: 100, termGrace: 0.1, reapGrace: 0.2)
        XCTAssertThrowsError(try runner.run(executableURL: helper, arguments: ["cap"], timeout: 2)) { error in
            guard case SecurityProcessError.outputCapExceeded(let stream, let count, let cleanup) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(stream, "stdout"); XCTAssertGreaterThan(count, 100); XCTAssertEqual(cleanup, .clean)
        }
        XCTAssertEqual(calls.reapedStatuses.count, 1, "Real waitpid returned the direct child's status")
        XCTAssertEqual(runner.state, .idle)
    }

    func testNativeReadyChildIgnoringTermIsKilledAndReaped() throws {
        let calls = RecordingSyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: calls, termGrace: 0.1, reapGrace: 0.3)
        let start = ContinuousClock.now
        XCTAssertThrowsError(try runner.run(executableURL: helper, arguments: ["ignore"], timeout: 0.5)) { error in
            guard case SecurityProcessError.timedOut(_, let cleanup) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(cleanup, .clean)
        }
        XCTAssertEqual(calls.signals.map { $0.0 }, [SIGTERM, SIGKILL])
        XCTAssertTrue(calls.signals.allSatisfy { $0.1 }, "READY emitted only after TERM-ignore installation must be observed before signals")
        XCTAssertEqual(calls.reapedStatuses.map { $0 & 0x7f }, [SIGKILL], "Actual wait status proves KILL termination and reaping")
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertEqual(runner.state, .idle)
    }

    func testNativeInjectedReadErrorKeepsCauseAndReapsChild() throws {
        let calls = RecordingSyscalls(injectReadError: true)
        let runner = DefaultSecurityProcessRunner(syscalls: calls, termGrace: 0.1, reapGrace: 0.3)
        XCTAssertThrowsError(try runner.run(executableURL: helper, arguments: ["read-error"], timeout: 2)) { error in
            guard case SecurityProcessError.outputReadFailed(let stream, let code, let cleanup) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(stream, "stdout"); XCTAssertEqual(code, EIO); XCTAssertEqual(cleanup, .clean)
        }
        XCTAssertEqual(calls.reapedStatuses.count, 1)
        XCTAssertEqual(runner.state, .idle)
    }

    func testNativeReapedChildWithFiniteDescendantWriterHasBoundedDrain() throws {
        let done = directory.appendingPathComponent("descendant-done")
        let calls = RecordingSyscalls()
        let runner = DefaultSecurityProcessRunner(syscalls: calls, drainBudget: 0.05)
        let start = ContinuousClock.now
        XCTAssertThrowsError(try runner.run(executableURL: helper, arguments: ["holder", done.path], timeout: 2)) { error in
            XCTAssertEqual(error as? SecurityProcessError, .outputDrainTimedOut(childExited: true))
        }
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(500))
        XCTAssertEqual(calls.reapedStatuses, [0], "Direct child was actually reaped with exit zero")
        XCTAssertTrue(calls.signals.isEmpty, "No signaling after direct child reap")
        // Finite wait for the synthetic descendant's completion marker; not a PID-death assertion.
        let deadline = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: done.path), ContinuousClock.now < deadline { usleep(10000) }
        XCTAssertEqual(try String(contentsOf: done), "done")
    }

    func testNativeInvalidUTF8ByteOnStderrStaysNonEmptyAndCausesDesktopRejection() throws {
        let output = try DefaultSecurityProcessRunner().run(executableURL: helper, arguments: ["invalid-stderr"], timeout: 2)
        XCTAssertEqual(output.termination, .exit(0))
        XCTAssertFalse(output.stderr.isEmpty, "Lossless UTF-8 decoding must retain invalid byte as non-empty stderr")
        XCTAssertEqual(output.stderr.utf8.count, 3, "0xFF byte decoded as UTF-8 replacement character U+FFFD (3 UTF-8 bytes)")

        // Compose Desktop rejection on it:
        XCTAssertThrowsError(try ClaudeDesktopIPC.decodeExecutionOutput(output)) { error in
            guard case ReadFailure.invalidPayload(let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(detail, "claude_desktop_helper_protocol_unexpected_stderr")
        }

        // Verify that the exact same stdout with empty stderr decodes to success:
        let cleanOutput = SecurityExecutionOutput(
            termination: .exit(0),
            stdoutData: output.stdoutData,
            stderr: ""
        )
        let outcome = try ClaudeDesktopIPC.decodeExecutionOutput(cleanOutput)
        XCTAssertEqual(
            outcome,
            ClaudeDesktopHelperOutcome.success(windows: [
                ClaudeDesktopHelperWindowPayload(id: "claude.five-hour", used: 46, resetUnixSeconds: 1770000000)
            ], cloudCredit: .notGranted, freeResets: nil, monthlySpend: nil, purchasedCredit: nil)
        )
    }
}

