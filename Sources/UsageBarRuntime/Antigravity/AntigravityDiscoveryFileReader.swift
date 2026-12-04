import Darwin
import Foundation
import UsageBarDomain

public struct AntigravityDiscoveryRecord: Sendable {
    public let pid: Int32
    public let httpsPort: Int
    public let csrfToken: SecretString
}

public enum AntigravityDiscoveryLookup: Sendable {
    case found(AntigravityDiscoveryRecord)
    case absent(Absence)

    public enum Absence: String, Sendable {
        case noDirectory
        case noRecordForProcess
        case onlyStaleRecords
    }
}

public enum AntigravityDiscoveryFileError: Error, Equatable, Sendable {
    case untrustedDirectory
    case directoryUnreadable(Int32)
    case tooManyFiles
    case rejectedFile(Rejection)
    case duplicateRecord

    public enum Rejection: String, Equatable, Sendable {
        case symlink
        case notRegularFile
        case wrongOwner
        case writableByOthers
        case tooLarge
        case unreadable
        case changedDuringRead
        case malformed
        case noHTTPSPort
    }
}

/// Looks up the daemon discovery record (`hub_*.json` or `ls_*.json`) for one Antigravity server process.
///
/// Measured 3 Dec 2026 on Antigravity.app 2.37.0 (pid 5011) and Antigravity IDE 2.9.0 hub (pid 4609):
/// `~/.gemini/antigravity/daemon` was mode 0700 owned by uid 502; both files (`hub_57235.json`,
/// `hub_57127.json`) were regular files, mode 0600, 140 bytes, written 1,110 ms and 110 ms after their
/// respective process start times.
///
/// A file mtime >= `processStart` rules out records left behind by an earlier process that reused the
/// same pid, though it cannot prove which same-user process wrote the file.
public struct AntigravityDiscoveryFileReader: Sendable {
    public static let defaultDirectory: URL = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent(".gemini/antigravity/daemon")

    enum Stage: Equatable, Sendable {
        case directoryOpened
        case fileChecked(name: String)
    }

    private static let maxDirectoryEntries = 256
    private static let maxMatchingFiles = 64
    private static let maxFileBytes = 4096

    private let directory: URL
    private let expectedOwner: uid_t
    private let stageHook: (@Sendable (Stage) -> Void)?

    public init(
        directory: URL = AntigravityDiscoveryFileReader.defaultDirectory,
        expectedOwner: uid_t = geteuid()
    ) {
        self.directory = directory
        self.expectedOwner = expectedOwner
        self.stageHook = nil
    }

    init(
        directory: URL,
        expectedOwner: uid_t,
        stageHook: @escaping @Sendable (Stage) -> Void
    ) {
        self.directory = directory
        self.expectedOwner = expectedOwner
        self.stageHook = stageHook
    }

    public func lookup(pid: Int32, startedAt processStart: Date) throws -> AntigravityDiscoveryLookup {
        // Pin the daemon directory by descriptor (Codex F5): O_DIRECTORY | O_NOFOLLOW ensures the final
        // component is a real directory, not a swapped symlink, and all later listing/file opens use
        // this descriptor rather than re-resolving the path.
        let dirfd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if dirfd < 0 {
            let err = errno
            switch err {
            case ENOENT:
                return .absent(.noDirectory)
            case ELOOP, ENOTDIR:
                throw AntigravityDiscoveryFileError.untrustedDirectory
            default:
                throw AntigravityDiscoveryFileError.directoryUnreadable(err)
            }
        }
        defer { close(dirfd) }

        var dirStat = stat()
        guard fstat(dirfd, &dirStat) == 0 else {
            throw AntigravityDiscoveryFileError.directoryUnreadable(errno)
        }
        guard dirStat.st_uid == expectedOwner, (dirStat.st_mode & 0o022) == 0 else {
            throw AntigravityDiscoveryFileError.untrustedDirectory
        }

        stageHook?(.directoryOpened)

        let matchingNames = try listMatchingFilenames(dirfd: dirfd)

        var firstUnattributedRejection: AntigravityDiscoveryFileError.Rejection?
        var sawStaleForPID = false
        var ourFreshOutcomes: [FreshFileOutcome] = []

        for name in matchingNames {
            try Task.checkCancellation()

            switch inspectFile(name: name, dirfd: dirfd, targetPID: pid, processStart: processStart) {
            case .skip:
                continue
            case .staleForTargetPID:
                sawStaleForPID = true
            case .unattributedRejection(let reason):
                if firstUnattributedRejection == nil {
                    firstUnattributedRejection = reason
                }
            case .targetFresh(let outcome):
                ourFreshOutcomes.append(outcome)
            }
        }

        if ourFreshOutcomes.count >= 2 {
            throw AntigravityDiscoveryFileError.duplicateRecord
        }
        if let only = ourFreshOutcomes.first {
            switch only {
            case .valid(let record):
                return .found(record)
            case .rejected(let reason):
                throw AntigravityDiscoveryFileError.rejectedFile(reason)
            }
        }
        if let firstUnattributedRejection {
            throw AntigravityDiscoveryFileError.rejectedFile(firstUnattributedRejection)
        }
        if sawStaleForPID {
            return .absent(.onlyStaleRecords)
        }
        return .absent(.noRecordForProcess)
    }

    private func listMatchingFilenames(dirfd: Int32) throws -> [String] {
        let dupFd = fcntl(dirfd, F_DUPFD_CLOEXEC, 0)
        guard dupFd >= 0 else {
            throw AntigravityDiscoveryFileError.directoryUnreadable(errno)
        }
        guard let dirp = fdopendir(dupFd) else {
            let err = errno
            close(dupFd)
            throw AntigravityDiscoveryFileError.directoryUnreadable(err)
        }
        defer { closedir(dirp) }

        var totalEntries = 0
        var matchingNames: [String] = []

        while true {
            errno = 0
            guard let entry = readdir(dirp) else {
                let err = errno
                if err != 0 {
                    throw AntigravityDiscoveryFileError.directoryUnreadable(err)
                }
                break
            }

            try Task.checkCancellation()

            let name = withUnsafeBytes(of: entry.pointee.d_name) { ptr in
                String(cString: ptr.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            if name == "." || name == ".." {
                continue
            }

            totalEntries += 1
            if totalEntries > Self.maxDirectoryEntries {
                throw AntigravityDiscoveryFileError.tooManyFiles
            }

            if (name.hasPrefix("hub_") || name.hasPrefix("ls_")) && name.hasSuffix(".json") {
                matchingNames.append(name)
                if matchingNames.count > Self.maxMatchingFiles {
                    throw AntigravityDiscoveryFileError.tooManyFiles
                }
            }
        }

        return matchingNames.sorted()
    }

    private enum FreshFileOutcome {
        case valid(AntigravityDiscoveryRecord)
        case rejected(AntigravityDiscoveryFileError.Rejection)
    }

    private enum FileInspection {
        case skip
        case staleForTargetPID
        case unattributedRejection(AntigravityDiscoveryFileError.Rejection)
        case targetFresh(FreshFileOutcome)
    }

    private func inspectFile(
        name: String,
        dirfd: Int32,
        targetPID: Int32,
        processStart: Date
    ) -> FileInspection {
        // O_NOFOLLOW prevents following a symlink swapped into the directory;
        // O_NONBLOCK keeps openat from blocking on a FIFO with no writer.
        let fileFd = openat(dirfd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fileFd < 0 {
            switch errno {
            case ENOENT:
                return .skip
            case ELOOP:
                return .unattributedRejection(.symlink)
            default:
                return .unattributedRejection(.unreadable)
            }
        }
        defer { close(fileFd) }

        var st1 = stat()
        guard fstat(fileFd, &st1) == 0 else {
            return .unattributedRejection(.unreadable)
        }
        guard (st1.st_mode & S_IFMT) == S_IFREG else {
            return .unattributedRejection(.notRegularFile)
        }
        guard st1.st_uid == expectedOwner else {
            return .unattributedRejection(.wrongOwner)
        }
        guard (st1.st_mode & 0o022) == 0 else {
            return .unattributedRejection(.writableByOthers)
        }
        guard st1.st_size <= Int64(Self.maxFileBytes) else {
            return .unattributedRejection(.tooLarge)
        }

        stageHook?(.fileChecked(name: name))

        // Read up to 4,097 bytes (one byte past the 4,096-byte limit) so a file that grows after
        // the first fstat is bounded and rejected even before the second fstat runs.
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: Self.maxFileBytes + 1)
        while data.count < Self.maxFileBytes + 1 {
            let remaining = (Self.maxFileBytes + 1) - data.count
            let bytesRead = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(fileFd, raw.baseAddress!, remaining)
            }
            if bytesRead > 0 {
                data.append(buffer, count: bytesRead)
            } else if bytesRead == 0 {
                break
            } else {
                if errno == EINTR { continue }
                return .unattributedRejection(.unreadable)
            }
        }

        if data.count > Self.maxFileBytes {
            return .unattributedRejection(.tooLarge)
        }

        // Second fstat (Codex F5): the open descriptor pins the inode, so the size, mtime and byte count
        // are what detect an in-place change during the read.
        var st2 = stat()
        guard fstat(fileFd, &st2) == 0 else {
            return .unattributedRejection(.unreadable)
        }
        guard st2.st_ino == st1.st_ino,
              st2.st_size == st1.st_size,
              st2.st_mtimespec.tv_sec == st1.st_mtimespec.tv_sec,
              st2.st_mtimespec.tv_nsec == st1.st_mtimespec.tv_nsec,
              Int64(data.count) == st1.st_size else {
            return .unattributedRejection(.changedDuringRead)
        }

        guard let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              let parsedPID = Self.parseIntegralInt(root["pid"], range: 1...Int(Int32.max)) else {
            return .unattributedRejection(.malformed)
        }

        guard Int32(parsedPID) == targetPID else {
            return .skip
        }

        let fileMtime = Date(
            timeIntervalSince1970: TimeInterval(st1.st_mtimespec.tv_sec)
                + TimeInterval(st1.st_mtimespec.tv_nsec) / 1_000_000_000
        )
        if fileMtime < processStart {
            return .staleForTargetPID
        }

        guard let rawPort = root["httpsPort"] else {
            return .targetFresh(.rejected(.noHTTPSPort))
        }
        guard let httpsPort = Self.parseIntegralInt(rawPort, range: 1...65535),
              let token = root["csrfToken"] as? String,
              Self.isValidToken(token) else {
            return .targetFresh(.rejected(.malformed))
        }

        return .targetFresh(.valid(AntigravityDiscoveryRecord(
            pid: Int32(parsedPID),
            httpsPort: httpsPort,
            csrfToken: SecretString(token)
        )))
    }

    private static func parseIntegralInt(_ value: Any?, range: ClosedRange<Int>) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let d = number.doubleValue
        guard d.isFinite, d.rounded(.towardZero) == d,
              d >= Double(range.lowerBound), d <= Double(range.upperBound) else {
            return nil
        }
        return Int(d)
    }

    private static func isValidToken(_ token: String) -> Bool {
        guard (32...128).contains(token.count) else { return false }
        return token.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30...0x39, // 0-9
                 0x41...0x46, // A-F
                 0x61...0x66, // a-f
                 0x2D:        // -
                return true
            default:
                return false
            }
        }
    }
}
