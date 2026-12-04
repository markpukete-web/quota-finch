import Foundation
import Darwin

/// The single place that decides how this app writes to disk.
///
/// Ported from `Sources/UsageBarCore/SecureStore.swift`, which the old
/// implementation still uses and which is deleted with it. Two behaviours it
/// exists to get right, both learned the hard way:
///
///  - **An existing file keeps its old mode.** Creating with 0600 attributes does
///    nothing if the file is already there at 0644, so modes are re-applied on
///    every write.
///  - **An atomic write replaces the inode.** `Data.write(options: .atomic)`
///    renames a temporary over the target, so permissions set beforehand do not
///    survive. Hardening happens *after* the write, every time.
///
/// **One deliberate difference from the original: failures propagate.** The
/// original used `try?` throughout, so a failed `chmod` left a file readable while
/// the write reported success. A permission requirement that fails silently is not
/// a requirement.
public enum SecureFileStore {
    public static let directoryPermissions = 0o700
    public static let filePermissions = 0o600

    public static func prepareDirectory(_ url: URL) throws {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        if manager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw POSIXError(.ENOTDIR)
            }
        } else {
            try manager.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: directoryPermissions]
            )
        }
        try manager.setAttributes([.posixPermissions: directoryPermissions], ofItemAtPath: url.path)
    }

    public static func harden(_ url: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: filePermissions], ofItemAtPath: url.path
        )
    }

    public static func write(_ data: Data, to url: URL) throws {
        try prepareDirectory(url.deletingLastPathComponent())
        try data.write(to: url, options: .atomic)
        try harden(url)
    }

    /// Appends one record and a newline to a JSON-lines file inside `directory`, with the protections the
    /// usage sample log was built with: the root must not be a symbolic link, the file is opened without
    /// following a link and without blocking, it must be a regular file, its mode is set to 0600 before any
    /// write, and an unterminated last line is repaired first. Moved here from `FileUsageSampleLog` on
    /// 6 Nov 2026 so the provider switch log shares it rather than a copy. Returns true when this append
    /// created the file.
    @discardableResult
    public static func appendLine(_ record: Data, to fileURL: URL, in directory: URL) throws -> Bool {
        // Root verification: lstat the root before prepareDirectory, which follows symlinks.
        // If the root is a symbolic link, throw and do nothing: no write, no enumeration, no deletion.
        var rootStat = stat()
        if lstat(directory.path, &rootStat) == 0 {
            if (rootStat.st_mode & S_IFMT) == S_IFLNK {
                throw POSIXError(.ELOOP)
            }
        }

        try prepareDirectory(directory)

        let filePath = fileURL.path

        let isNewFile = (access(filePath, F_OK) != 0)

        // Open with O_NONBLOCK and O_NOFOLLOW: O_NONBLOCK prevents open(2) from blocking if the
        // file path was swapped to a FIFO, preserving bounded execution without stalling the
        // coordinator actor. O_NOFOLLOW rejects a symlink at the file path.
        let fd = open(filePath, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0o600)
        if fd < 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
        }

        // Prove the descriptor is a non-symlink regular file before modifying it. O_NOFOLLOW
        // rejects symlinks but accepts FIFOs and special device nodes; fstat verifies S_IFREG
        // before any mode change, read or write, ensuring foreign nodes (e.g. FIFOs) are not touched.
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw POSIXError(.EFTYPE)
        }

        // 23 Sep 2026: Harden descriptor permissions to 0600 on the verified regular file,
        // before any read, tail repair, or record write. In-place appends cannot rely on atomic-rename
        // post-write hardening (which briefly exposed new records in pre-existing 0644 files);
        // failing fchmod throws before any record is appended to disk.
        if fchmod(fd, 0o600) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        // Repair unterminated tail if a previous write was interrupted or edited externally.
        // pread must return exactly 1 byte: -1 throws the captured POSIX error, and 0 throws an
        // I/O error indicating unexpected EOF/truncation. Only on 1 is the trailing byte compared.
        if st.st_size > 0 {
            var lastByte: UInt8 = 0
            let bytesRead = pread(fd, &lastByte, 1, off_t(st.st_size - 1))
            if bytesRead == -1 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            } else if bytesRead == 0 {
                throw POSIXError(.EIO)
            } else if bytesRead == 1 {
                if lastByte != 0x0A {
                    let nl: [UInt8] = [0x0A]
                    let written = Darwin.write(fd, nl, 1)
                    if written != 1 {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
            }
        }

        // Append the record and newline in a single write.
        var recordData = record
        recordData.append(0x0A)
        try handle.write(contentsOf: recordData)
        return isNewFile
    }
}
