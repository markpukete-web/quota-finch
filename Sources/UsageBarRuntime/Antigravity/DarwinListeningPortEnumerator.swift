import Darwin
import Foundation
import UsageBarDomain

/// Listening TCP ports for one exact process, read from its file-descriptor
/// table through libproc. No subprocess, no fileports.
///
/// `[]` is returned only after a complete, permitted, non-truncated,
/// structurally valid scan. Every failure to establish that completeness
/// throws, because "we could not look" and "there is nothing to see" must not
/// become the same answer.
public final class DarwinListeningPortEnumerator: ListeningPortEnumerator, Sendable {
    /// Advertised FD-table bytes above which the scan fails rather than truncates.
    /// 1 MiB is the application's own deliberate memory ceiling, which must not
    /// silently expand because an administrator raised a kernel tunable.
    ///
    /// Sizing derivation: libproc's null-buffer query returns (fd_nfiles + 20) * sizeof(proc_fdinfo).
    /// With the measured setting on this development machine, kern.maxfilesperproc = 92,160,
    /// a saturated table advertises (92,160 + 20) * 8 = 737,440 bytes. With our one-record guard (8 bytes),
    /// that is 737,448 bytes, leaving 311,128 bytes of headroom under 1,048,576 (42.2%).
    /// The largest kern.maxfilesperproc that still fits is 131,051. Fixing the ceiling
    /// here also avoids needing a sysctl allowance in a second file.
    public static let maxFDTableBytes: Int32 = 1_048_576

    /// What a libproc call returned, with the `errno` captured at the call site.
    /// Pairing them in one value is what stops production or a test from reading
    /// a stale `errno` — the zero-return-plus-`EPERM` case depends on it.
    struct LibprocResult: Sendable, Equatable {
        let returned: Int32
        let err: Int32
    }

    enum ScanOutcome: Sendable, Equatable {
        case foundPorts(count: Int)
        case completedWithNoListeningSockets
        case ignoredListeners(found: Int, ignored: Int)
    }

    private enum ListeningSocket {
        case loopbackV4(Int)
        case otherAddress
    }

    typealias FDListRunner = @Sendable (_ pid: Int32, _ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> LibprocResult
    typealias FDInfoRunner = @Sendable (_ pid: Int32, _ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> LibprocResult
    typealias ScanObserver = @Sendable (ProcessHandle, ScanOutcome) -> Void

    private let processEnumerator: any ProcessEnumerator
    private let fdListRunner: FDListRunner
    private let fdInfoRunner: FDInfoRunner
    private let observer: ScanObserver

    public init(processEnumerator: any ProcessEnumerator) {
        self.processEnumerator = processEnumerator
        self.fdListRunner = DarwinListeningPortEnumerator.defaultFDListRunner
        self.fdInfoRunner = DarwinListeningPortEnumerator.defaultFDInfoRunner
        self.observer = { _, _ in }
    }

    init(
        processEnumerator: any ProcessEnumerator,
        fdListRunner: FDListRunner? = nil,
        fdInfoRunner: FDInfoRunner? = nil,
        observer: @escaping ScanObserver = { _, _ in }
    ) {
        self.processEnumerator = processEnumerator
        self.fdListRunner = fdListRunner ?? DarwinListeningPortEnumerator.defaultFDListRunner
        self.fdInfoRunner = fdInfoRunner ?? DarwinListeningPortEnumerator.defaultFDInfoRunner
        self.observer = observer
    }

    public func listeningTCPPorts(for process: ProcessHandle) throws -> [Int] {
        guard process.pid > 0 else {
            throw ProcessInspectionError.enumerationFailed("PID must be a positive integer")
        }
        guard try processEnumerator.isAlive(process) else {
            throw ProcessInspectionError.processGone
        }

        var found: [Int] = []
        var ignoredCount = 0
        for descriptor in try listDescriptors(pid: process.pid)
        where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            switch try listeningPort(pid: process.pid, fd: descriptor.proc_fd) {
            case .loopbackV4(let port):
                found.append(port)
            case .otherAddress:
                ignoredCount += 1
            case nil:
                break
            }
        }

        guard try processEnumerator.isAlive(process) else {
            throw ProcessInspectionError.processGone
        }

        let ports = DarwinListeningPortEnumerator.normalisePorts(found)
        let outcome: ScanOutcome
        if ignoredCount > 0 {
            outcome = .ignoredListeners(found: ports.count, ignored: ignoredCount)
        } else if ports.isEmpty {
            outcome = .completedWithNoListeningSockets
        } else {
            outcome = .foundPorts(count: ports.count)
        }
        observer(process, outcome)
        return ports
    }

    /// Deduplicate in discovery order, then sort. The dedupe deliberately does not
    /// go through `Set` iteration: `Set` order is hash-seed dependent, so a test
    /// could not tell a sorted result from an unsorted one reliably. Keeping the
    /// intermediate array in FD order means removing `sorted()` changes the output
    /// for an unordered input every single run.
    static func normalisePorts(_ ports: [Int]) -> [Int] {
        var seen = Set<Int>()
        var unique: [Int] = []
        for port in ports where seen.insert(port).inserted {
            unique.append(port)
        }
        return unique.sorted()
    }

    private func listDescriptors(pid: Int32) throws -> [proc_fdinfo] {
        let stride = Int32(MemoryLayout<proc_fdinfo>.stride)

        let sizeQuery = fdListRunner(pid, nil, 0)
        guard sizeQuery.returned > 0 else {
            throw DarwinListeningPortEnumerator.failure(
                "proc_pidinfo(PROC_PIDLISTFDS) size query", pid: pid, result: sizeQuery
            )
        }
        guard sizeQuery.returned % stride == 0 else {
            throw ProcessInspectionError.enumerationFailed(
                "proc_pidinfo(PROC_PIDLISTFDS) advertised \(sizeQuery.returned) bytes for pid \(pid), not a whole number of records"
            )
        }
        // Bound the advertised value BEFORE adding the guard record. Int32 addition
        // traps on overflow, and an aligned positive return near Int32.max would
        // otherwise crash here instead of producing the honest inspection failure
        // the contract requires.
        guard sizeQuery.returned <= DarwinListeningPortEnumerator.maxFDTableBytes - stride else {
            throw ProcessInspectionError.enumerationFailed(
                "proc_pidinfo(PROC_PIDLISTFDS) advertised \(sizeQuery.returned) bytes for pid \(pid), above the inspection ceiling"
            )
        }
        // One guard record beyond what the kernel advertised. The population call
        // clamps its walk to the buffer it is given and reports the bytes it
        // copied, so a result that exactly fills the buffer cannot be told apart
        // from a truncated one. The guard record turns "filled the buffer" into a
        // reliable signal that the table outgrew the query.
        let capacityBytes = sizeQuery.returned + stride

        var buffer = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(capacityBytes / stride))
        let populated = buffer.withUnsafeMutableBytes { raw in
            fdListRunner(pid, raw.baseAddress, capacityBytes)
        }
        guard populated.returned > 0 else {
            throw DarwinListeningPortEnumerator.failure(
                "proc_pidinfo(PROC_PIDLISTFDS) populate", pid: pid, result: populated
            )
        }
        guard populated.returned % stride == 0 else {
            throw ProcessInspectionError.enumerationFailed(
                "proc_pidinfo(PROC_PIDLISTFDS) reported \(populated.returned) bytes for pid \(pid), not a whole number of records"
            )
        }
        guard populated.returned < capacityBytes else {
            throw ProcessInspectionError.enumerationFailed(
                "proc_pidinfo(PROC_PIDLISTFDS) filled the \(capacityBytes) bytes supplied for pid \(pid); the table may be truncated"
            )
        }
        return Array(buffer.prefix(Int(populated.returned / stride)))
    }

    /// Only IPv4 listeners bound to `127.0.0.1` are returned.
    ///
    /// Measured 3 Dec 2026 against Antigravity.app (pid 5011), Antigravity IDE hub (pid 4609), and
    /// Quota Finch's owned `agy` child (pid 58104): every listener on all three processes had
    /// `insi_vflag == 1` (`INI_IPV4`) and address `127.0.0.1`. Because `AntigravityLoopbackHTTPClient`
    /// connects exclusively to `127.0.0.1:<port>`, a listener on another address (`0.0.0.0`, `127.0.0.2`,
    /// or `::1`) is not the endpoint the client reaches and could collide on port number with another
    /// process's `127.0.0.1` listener.
    private func listeningPort(pid: Int32, fd: Int32) throws -> ListeningSocket? {
        var info = socket_fdinfo()
        let expected = Int32(MemoryLayout<socket_fdinfo>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            fdInfoRunner(pid, fd, UnsafeMutableRawPointer(pointer), expected)
        }

        guard result.returned > 0 else {
            // The descriptor closed between listing and inspection. A closed
            // socket is not a listening socket: benign absence, not a failure,
            // and not a reason to rescan.
            if result.err == EBADF { return nil }
            throw DarwinListeningPortEnumerator.failure("proc_pidfdinfo(PROC_PIDFDSOCKETINFO) for fd \(fd)", pid: pid, result: result)
        }
        guard result.returned == expected else {
            throw ProcessInspectionError.enumerationFailed(
                "proc_pidfdinfo(PROC_PIDFDSOCKETINFO) returned \(result.returned) bytes for pid \(pid) fd \(fd), expected \(expected)"
            )
        }

        guard info.psi.soi_kind == Int32(SOCKINFO_TCP) else { return nil }
        guard info.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else { return nil }

        let ini = info.psi.soi_proto.pri_tcp.tcpsi_ini
        let networkOrder = UInt16(truncatingIfNeeded: ini.insi_lport)
        let port = Int(UInt16(bigEndian: networkOrder))
        guard (1...65535).contains(port) else {
            throw ProcessInspectionError.enumerationFailed(
                "proc_pidfdinfo(PROC_PIDFDSOCKETINFO) reported port \(port) for pid \(pid) fd \(fd)"
            )
        }

        let isIPv4 = (ini.insi_vflag & UInt8(INI_IPV4)) != 0
        let isLoopbackV4 = ini.insi_laddr.ina_46.i46a_addr4.s_addr == inet_addr("127.0.0.1")
        guard isIPv4 && isLoopbackV4 else {
            return .otherAddress
        }
        return .loopbackV4(port)
    }

    /// A zero or negative return is a failure whose meaning lives in `errno`.
    /// `0` with `EPERM` is the case that matters: the kernel refused inspection
    /// and the user-space wrapper reported it as a count of zero.
    private static func failure(_ call: String, pid: Int32, result: LibprocResult) -> ProcessInspectionError {
        switch result.err {
        case EPERM, EACCES:
            return .enumerationFailed("\(call) permission denied for pid \(pid)")
        case ESRCH:
            return .processGone
        default:
            return .enumerationFailed("\(call) failed for pid \(pid) with errno \(result.err)")
        }
    }

    typealias RawPIDInfoCall = @Sendable (_ pid: Int32, _ flavor: Int32, _ arg: UInt64, _ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32
    typealias RawPIDFDInfoCall = @Sendable (_ pid: Int32, _ fd: Int32, _ flavor: Int32, _ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32

    /// Clear immediately before the call, capture immediately after. These two
    /// helpers are the only place either happens, and they take the raw syscall
    /// as a parameter so a test can reach the discipline itself. A test that
    /// injects a preformed `LibprocResult` proves only that the consumer reads
    /// it correctly; it says nothing about whether production cleared or captured.
    static func captureFDList(
        pid: Int32, buffer: UnsafeMutableRawPointer?, size: Int32, rawCall: RawPIDInfoCall
    ) -> LibprocResult {
        errno = 0
        let returned = rawCall(pid, PROC_PIDLISTFDS, 0, buffer, size)
        return LibprocResult(returned: returned, err: errno)
    }

    static func captureFDInfo(
        pid: Int32, fd: Int32, buffer: UnsafeMutableRawPointer?, size: Int32, rawCall: RawPIDFDInfoCall
    ) -> LibprocResult {
        errno = 0
        let returned = rawCall(pid, fd, PROC_PIDFDSOCKETINFO, buffer, size)
        return LibprocResult(returned: returned, err: errno)
    }

    private static let defaultFDListRunner: FDListRunner = { pid, buffer, size in
        captureFDList(pid: pid, buffer: buffer, size: size) { p, flavor, arg, buf, sz in
            proc_pidinfo(p, flavor, arg, buf, sz)
        }
    }

    private static let defaultFDInfoRunner: FDInfoRunner = { pid, fd, buffer, size in
        captureFDInfo(pid: pid, fd: fd, buffer: buffer, size: size) { p, d, flavor, buf, sz in
            proc_pidfdinfo(p, d, flavor, buf, sz)
        }
    }
}
