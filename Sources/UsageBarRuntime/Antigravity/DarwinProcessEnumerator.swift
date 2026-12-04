import Darwin
import Foundation
import UsageBarDomain

public final class DarwinProcessEnumerator: ProcessEnumerator, Sendable {
    // Internal type definitions for test seams
    typealias PIDsRunner = @Sendable () throws -> [Int32]
    typealias PIDPathRunner = @Sendable (Int32) throws -> String
    typealias BSDInfoRunner = @Sendable (Int32) throws -> (sec: time_t, usec: Int32)?
    typealias SysctlArgsRunner = @Sendable (Int32) throws -> Data
    typealias RawProcListPIDs = @Sendable (UnsafeMutablePointer<Int32>?, Int32) -> Int32

    private let pidsRunner: PIDsRunner
    private let pidPathRunner: PIDPathRunner
    private let bsdInfoRunner: BSDInfoRunner
    private let sysctlArgsRunner: SysctlArgsRunner

    public init() {
        self.pidsRunner = DarwinProcessEnumerator.defaultPIDsRunner
        self.pidPathRunner = DarwinProcessEnumerator.defaultPIDPathRunner
        self.bsdInfoRunner = DarwinProcessEnumerator.defaultBSDInfoRunner
        self.sysctlArgsRunner = DarwinProcessEnumerator.defaultSysctlArgsRunner
    }

    init(
        pidsRunner: PIDsRunner? = nil,
        pidPathRunner: PIDPathRunner? = nil,
        bsdInfoRunner: BSDInfoRunner? = nil,
        sysctlArgsRunner: SysctlArgsRunner? = nil
    ) {
        self.pidsRunner = pidsRunner ?? DarwinProcessEnumerator.defaultPIDsRunner
        self.pidPathRunner = pidPathRunner ?? DarwinProcessEnumerator.defaultPIDPathRunner
        self.bsdInfoRunner = bsdInfoRunner ?? DarwinProcessEnumerator.defaultBSDInfoRunner
        self.sysctlArgsRunner = sysctlArgsRunner ?? DarwinProcessEnumerator.defaultSysctlArgsRunner
    }

    public func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
        let allPIDs = try pidsRunner()
        var matches: [ProcessHandle] = []

        for pid in allPIDs {
            guard let execPath = try currentExecutablePath(pid) else {
                continue
            }
            if execPath != path {
                // proc_pidpath moves when agy updates itself under a running child: the binary becomes
                // agy.<ts>.old, then is unlinked and the path reads "" (runPIDPath's ENOENT). A candidate
                // for that is a current path that is empty or is the requested path plus a suffix; only
                // candidates are asked for their exec-time path, the one the record was written from,
                // so an ordinary scan reads no args at all (1 of 848 pids was a candidate on 2026-09-16).
                // "Gone" is an answer and skips the pid, from either read. Any other failure to read a candidate's args
                // propagates: an empty result deletes the ownership record at the supervisor, a thrown
                // one keeps it, and a child we could not inspect must keep its record.
                guard execPath.isEmpty || execPath.hasPrefix(path + ".") else {
                    continue
                }
                let launchPath: String
                do {
                    launchPath = try execTimePath(pid)
                } catch ProcessInspectionError.processGone {
                    continue
                }
                guard launchPath == path else {
                    continue
                }
            }

            guard let bsdInfo = try bsdInfoRunner(pid) else {
                continue
            }

            let startTimeMicros = Int64(bsdInfo.sec) * 1_000_000 + Int64(bsdInfo.usec)
            let startSeconds = Double(bsdInfo.sec) + Double(bsdInfo.usec) / 1_000_000.0
            let startTime = Date(timeIntervalSince1970: startSeconds)

            matches.append(ProcessHandle(
                pid: pid,
                startTime: startTime,
                startTimeMicros: startTimeMicros,
                executablePath: path
            ))
        }

        return matches.sorted(by: { $0.pid < $1.pid })
    }

    public func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? {
        guard try isAlive(process) else {
            throw ProcessInspectionError.processGone
        }
        switch flag {
        case .csrfToken:
            let data = try sysctlArgsRunner(process.pid)
            let args = try DarwinProcessEnumerator.parseArgv(from: data)
            let token = try DarwinProcessEnumerator.extractCSRFToken(from: args)
            guard try isAlive(process) else {
                throw ProcessInspectionError.processGone
            }
            return token
        }
    }

    public func isAlive(_ process: ProcessHandle) throws -> Bool {
        guard let bsdInfo = try bsdInfoRunner(process.pid) else {
            return false
        }

        let currentMicros = Int64(bsdInfo.sec) * 1_000_000 + Int64(bsdInfo.usec)
        guard currentMicros == process.startTimeMicros else {
            return false
        }

        guard let currentPath = try currentExecutablePath(process.pid) else {
            return false
        }
        if currentPath == process.executablePath {
            return true
        }
        // proc_pidpath names the binary's current path, and agy's self-updater moves it: the
        // running binary becomes agy.<ts>.old and is later unlinked. On 2026-09-16 14:51 that made
        // this check call live child 21348 dead; Finch spawned 23019 and 21348 ran on for 74 minutes
        // with its two ports open. The exec-time path is the one the record was written from.
        // Only "the process has gone" is an answer; a denied or malformed args read is not, and it
        // propagates like every other inspection failure here, so a caller never mistakes it for death.
        do {
            return try execTimePath(process.pid) == process.executablePath
        } catch ProcessInspectionError.processGone {
            return false
        }
    }

    public func currentProcessHandle() throws -> ProcessHandle? {
        let pid = ProcessInfo.processInfo.processIdentifier
        guard let execPath = try currentExecutablePath(pid),
              !execPath.isEmpty,
              let bsdInfo = try bsdInfoRunner(pid) else {
            return nil
        }
        let startTimeMicros = Int64(bsdInfo.sec) * 1_000_000 + Int64(bsdInfo.usec)
        let startSeconds = Double(bsdInfo.sec) + Double(bsdInfo.usec) / 1_000_000.0
        return ProcessHandle(
            pid: pid,
            startTime: Date(timeIntervalSince1970: startSeconds),
            startTimeMicros: startTimeMicros,
            executablePath: execPath
        )
    }

    // MARK: - Current path, corroborated

    /// The current path from proc_pidpath, "" when the process is alive but its path cannot be read,
    /// nil when the process is gone.
    ///
    /// proc_pidpath's ESRCH is what a zombie and an exited pid answer (pid 70803, 2026-09-17), but XNU
    /// also answers it for a live process whose text vnode cannot be acquired (Codex, plan review
    /// 2026-09-17, from proc_pidpathinfo_internal; not reproduced here). One answer is not death:
    /// a fresh proc_pidinfo decides. nil there is the kernel's second "gone"; a successful read means
    /// live with an unreadable path, which is the unlinked-binary case and takes the same route.
    private func currentExecutablePath(_ pid: Int32) throws -> String? {
        do {
            return try pidPathRunner(pid)
        } catch ProcessInspectionError.processGone {
            guard try bsdInfoRunner(pid) != nil else {
                return nil
            }
            return ""
        }
    }

    // MARK: - Exec-time path

    /// The path the kernel recorded at exec time: the first string of KERN_PROCARGS2, before argv.
    /// proc_pidpath names the binary's *current* path instead. agy's self-updater renames the
    /// running binary to agy.<ts>.old and later unlinks it; measured 2026-09-16
    /// (scratch/defect3-pidpath-after-rename-2026-09-16.txt) proc_pidpath follows the rename and
    /// then reads "" after the unlink, while this string never moves. It is what the ownership
    /// record was written from, so it is the value that identifies the child across an update.
    static func parseExecutablePath(from data: Data) throws -> String {
        let headerSize = MemoryLayout<Int32>.size
        guard data.count > headerSize,
              let nullIndex = data[headerSize...].firstIndex(of: 0),
              nullIndex > headerSize,
              let path = String(data: data[headerSize..<nullIndex], encoding: .utf8) else {
            throw ProcessInspectionError.malformedArguments
        }
        return path
    }

    private func execTimePath(_ pid: Int32) throws -> String {
        try DarwinProcessEnumerator.parseExecutablePath(from: sysctlArgsRunner(pid))
    }

    // MARK: - Argv Parser

    static func parseArgv(from data: Data) throws -> [String] {
        guard data.count >= MemoryLayout<Int32>.size else {
            throw ProcessInspectionError.malformedArguments
        }

        let argcRaw: Int32 = data.withUnsafeBytes { raw in
            raw.load(as: Int32.self)
        }
        let argc = Int(argcRaw)
        guard argc >= 0, argc <= 100_000 else {
            throw ProcessInspectionError.malformedArguments
        }

        var offset = MemoryLayout<Int32>.size

        // Step 1: Skip executable path up to first null byte
        guard let firstNullIndex = data[offset...].firstIndex(of: 0) else {
            throw ProcessInspectionError.malformedArguments
        }
        offset = firstNullIndex + 1

        // Step 2: Skip trailing padding null bytes
        while offset < data.count && data[offset] == 0 {
            offset += 1
        }

        // Step 3: Parse exactly argc arguments
        var args: [String] = []
        args.reserveCapacity(argc)

        for _ in 0..<argc {
            guard offset < data.count else {
                throw ProcessInspectionError.malformedArguments
            }

            guard let nullIndex = data[offset...].firstIndex(of: 0) else {
                throw ProcessInspectionError.malformedArguments
            }

            let argData = data[offset..<nullIndex]
            guard let argString = String(data: argData, encoding: .utf8) else {
                throw ProcessInspectionError.malformedArguments
            }

            args.append(argString)
            offset = nullIndex + 1
        }

        return args
    }

    static func extractCSRFToken(from args: [String]) throws -> SecretString? {
        var foundToken: String? = nil
        let targetFlag = "--csrf_token"
        let targetEqualPrefix = "--csrf_token="

        var i = 0
        while i < args.count {
            let arg = args[i]

            if arg.hasPrefix(targetEqualPrefix) {
                let value = String(arg.dropFirst(targetEqualPrefix.count))
                guard !value.isEmpty else {
                    throw ProcessInspectionError.malformedArguments
                }
                if foundToken != nil {
                    throw ProcessInspectionError.duplicateFlag
                }
                foundToken = value
                i += 1
            } else if arg == targetFlag {
                guard i + 1 < args.count else {
                    throw ProcessInspectionError.malformedArguments
                }
                let value = args[i + 1]
                guard !value.isEmpty, value != targetFlag, !value.hasPrefix(targetEqualPrefix) else {
                    throw ProcessInspectionError.malformedArguments
                }
                if foundToken != nil {
                    throw ProcessInspectionError.duplicateFlag
                }
                foundToken = value
                i += 2
            } else {
                i += 1
            }
        }

        guard let token = foundToken else {
            return nil
        }
        return SecretString(token)
    }

    // MARK: - Default Darwin Runners

    static func runPIDs(rawProcList: RawProcListPIDs) throws -> [Int32] {
        let count = rawProcList(nil, 0)
        guard count > 0 else {
            throw ProcessInspectionError.enumerationFailed("proc_listallpids returned count <= 0")
        }

        var pids = [Int32](repeating: 0, count: Int(count))
        let pidsPopulated = rawProcList(&pids, Int32(pids.count * MemoryLayout<Int32>.size))
        guard pidsPopulated > 0 else {
            throw ProcessInspectionError.enumerationFailed("proc_listallpids failed to populate buffer")
        }

        let actualCount = min(Int(pidsPopulated), pids.count)
        return Array(pids.prefix(actualCount).filter { $0 > 0 })
    }

    private static let defaultPIDsRunner: PIDsRunner = {
        try DarwinProcessEnumerator.runPIDs { buffer, size in
            proc_listallpids(buffer, size)
        }
    }

    typealias RawPIDPath = @Sendable (Int32, UnsafeMutablePointer<CChar>?, UInt32) -> Int32
    typealias RawPIDInfo = @Sendable (Int32, Int32, UInt64, UnsafeMutableRawPointer?, Int32) -> Int32
    typealias RawSysctl = @Sendable (
        _ mib: UnsafeMutablePointer<Int32>, _ mibCount: u_int,
        _ buffer: UnsafeMutableRawPointer?, _ size: UnsafeMutablePointer<Int>?
    ) -> Int32

    static func runPIDPath(pid: Int32, rawPIDPath: RawPIDPath) throws -> String {
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        errno = 0
        let len = rawPIDPath(pid, &pathBuffer, UInt32(pathBuffer.count))
        let capturedErrno = errno
        guard len > 0 else {
            // An empty path is not a match by path, and it is not death either. The scan may still
            // identify such a pid by its exec-time path (see processes(matchingExecutable:)); returning ""
            // here hands it that chance instead of throwing, and can never invent a match on its own.
            // ESRCH: no such process — exited between listallpids and this call, or a zombie, which the
            // kernel reports the same way (pid 70803, 2026-09-17). Thrown, not folded into "": "" makes
            // the pid a rename candidate at processes(matchingExecutable:), and KERN_PROCARGS2 answers
            // EINVAL for a gone pid, which failed every Antigravity read for three hours on 2026-09-17.
            // The instance's currentExecutablePath corroborates before treating this as death.
            if capturedErrno == ESRCH {
                throw ProcessInspectionError.processGone
            }
            // ENOENT: process is alive but its backing binary was unlinked after launch (agy's updater,
            // measured 2026-09-16). "" hands the scan its chance to match by exec-time path.
            if capturedErrno == ENOENT {
                return ""
            }
            if capturedErrno == EPERM {
                throw ProcessInspectionError.enumerationFailed("proc_pidpath permission denied for pid \(pid)")
            }
            throw ProcessInspectionError.enumerationFailed("proc_pidpath failed for pid \(pid) with errno \(capturedErrno)")
        }
        return String(cString: pathBuffer)
    }

    static func runBSDInfo(pid: Int32, rawPIDInfo: RawPIDInfo) throws -> (sec: time_t, usec: Int32)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        errno = 0
        let bytes = rawPIDInfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        let capturedErrno = errno
        if bytes <= 0 {
            if capturedErrno == ESRCH {
                return nil
            }
            if capturedErrno == EPERM {
                throw ProcessInspectionError.enumerationFailed("proc_pidinfo permission denied for pid \(pid)")
            }
            throw ProcessInspectionError.enumerationFailed("proc_pidinfo failed for pid \(pid) with errno \(capturedErrno)")
        }
        guard bytes == size else {
            throw ProcessInspectionError.enumerationFailed("proc_pidinfo returned short read for pid \(pid)")
        }
        return (sec: time_t(info.pbi_start_tvsec), usec: Int32(info.pbi_start_tvusec))
    }

    static func runSysctlArgs(pid: Int32, rawSysctl: RawSysctl) throws -> Data {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0

        // Determine size
        errno = 0
        let status = rawSysctl(&mib, u_int(mib.count), nil, &size)
        let sizeErrno = errno
        guard status == 0 else {
            if sizeErrno == ESRCH {
                throw ProcessInspectionError.processGone
            }
            throw ProcessInspectionError.enumerationFailed("sysctl size query failed with errno \(sizeErrno)")
        }

        guard size > 0 else {
            throw ProcessInspectionError.processGone
        }

        var buffer = [UInt8](repeating: 0, count: size)
        errno = 0
        let readStatus = rawSysctl(&mib, u_int(mib.count), &buffer, &size)
        let readErrno = errno
        guard readStatus == 0 else {
            if readErrno == ESRCH {
                throw ProcessInspectionError.processGone
            }
            throw ProcessInspectionError.enumerationFailed("sysctl data read failed with errno \(readErrno)")
        }

        return Data(buffer.prefix(size))
    }

    private static let defaultPIDPathRunner: PIDPathRunner = { pid in
        try DarwinProcessEnumerator.runPIDPath(pid: pid) { p, buf, len in
            proc_pidpath(p, buf, len)
        }
    }

    private static let defaultBSDInfoRunner: BSDInfoRunner = { pid in
        try DarwinProcessEnumerator.runBSDInfo(pid: pid) { p, flavor, arg, buf, size in
            proc_pidinfo(p, flavor, arg, buf, size)
        }
    }

    private static let defaultSysctlArgsRunner: SysctlArgsRunner = { pid in
        try DarwinProcessEnumerator.runSysctlArgs(pid: pid) { mib, mibCount, buffer, size in
            sysctl(mib, mibCount, buffer, size, nil, 0)
        }
    }
}
