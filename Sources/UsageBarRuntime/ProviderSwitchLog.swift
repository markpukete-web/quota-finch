import Foundation
import UsageBarDomain

public protocol ProviderSwitchRecording: Sendable {
    func append(_ record: ProviderSwitchRecord) throws
}

/// JSON lines in `provider-switches.jsonl`, written with the same protections as the usage samples, and read with
/// the same ones as `FileUsageHistoryReader`.
// Concurrency: appends come only from the status item's serial switch chain on the main actor. Reads come from the
// History loader's detached task. It holds only let properties: no lock, no @unchecked Sendable.
public final class FileProviderSwitchLog: ProviderSwitchRecording, ProviderSwitchReading {
    public static let fileName = "provider-switches.jsonl"
    /// About 14,200 Codex records of 71-75 bytes: nearly four years at ten clicks a day. Over it the read is
    /// unreadable and History draws no off bands (slice 2 plan, Task 2, size cap; Codex F6, 6 Nov 2026).
    public static let maxFileBytes = 1024 * 1024
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func append(_ record: ProviderSwitchRecord) throws {
        let encoder = CacheCoding.encoder()
        encoder.outputFormatting = [.sortedKeys]
        try SecureFileStore.appendLine(try encoder.encode(record),
                                       to: directory.appendingPathComponent(Self.fileName),
                                       in: directory)
    }

    /// Mirrors `FileUsageHistoryReader.read`: the directory with `O_DIRECTORY | O_NOFOLLOW`, the file with `openat`
    /// and `O_NOFOLLOW | O_NONBLOCK`, a regular file by `fstat`, the size capped, exactly `st_size` bytes read. A
    /// missing directory or file is an empty, clean read: off has never been used. Every other failure is
    /// `unreadable`, so History draws no band it cannot prove.
    public func readSwitches() -> ProviderSwitchRead {
        let unreadable = ProviderSwitchRead(records: [], skippedLines: 0, unreadable: true)
        let empty = ProviderSwitchRead(records: [], skippedLines: 0, unreadable: false)

        let dirfd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirfd >= 0 else { return errno == ENOENT ? empty : unreadable }
        defer { close(dirfd) }

        let fileFd = openat(dirfd, Self.fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fileFd >= 0 else { return errno == ENOENT ? empty : unreadable }
        defer { close(fileFd) }

        var st = stat()
        guard fstat(fileFd, &st) == 0 else { return unreadable }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return unreadable }
        guard st.st_size >= 0 && st.st_size <= Self.maxFileBytes else { return unreadable }

        let fileSize = Int(st.st_size)
        var data = Data(count: fileSize)
        var bytesRead = 0
        while bytesRead < fileSize {
            let n = data.withUnsafeMutableBytes { raw -> Int in
                pread(fileFd, raw.baseAddress!.advanced(by: bytesRead), fileSize - bytesRead, off_t(bytesRead))
            }
            if n < 0 && errno == EINTR { continue }
            // An error, or 0 because the file shrank while reading: discard all of it, as the sample reader does.
            guard n > 0 else { return unreadable }
            bytesRead += n
        }

        // Unlike today's sample file, an unterminated final fragment counts as skipped. An append is in flight
        // only during a click, and the reload after that click reads the whole line.
        let decoder = CacheCoding.decoder()
        var records: [ProviderSwitchRecord] = []
        var skippedLines = 0
        var lineStart = data.startIndex
        for index in data.indices where data[index] == 0x0A {
            if index > lineStart {
                if let record = try? decoder.decode(ProviderSwitchRecord.self, from: data[lineStart..<index]) {
                    records.append(record)
                } else {
                    skippedLines += 1
                }
            }
            lineStart = data.index(after: index)
        }
        if lineStart < data.endIndex { skippedLines += 1 }
        return ProviderSwitchRead(records: records, skippedLines: skippedLines, unreadable: false)
    }
}
