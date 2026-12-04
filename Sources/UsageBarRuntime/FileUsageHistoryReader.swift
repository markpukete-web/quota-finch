import Foundation
import Darwin
import UsageBarDomain

// Concurrency: only immutable `let` properties, so it is Sendable without @unchecked.
public final class FileUsageHistoryReader: UsageHistoryReading, Sendable {
    enum Stage: Equatable, Sendable {
        case directoryOpened
        case listed
        case fileStatted(String)
    }

    public let directory: URL
    public let maxFileBytes: Int
    let stageHook: (@Sendable (Stage) -> Void)?
    let readEntry: @Sendable (UnsafeMutablePointer<DIR>) -> UnsafeMutablePointer<dirent>?

    public init(directory: URL, maxFileBytes: Int = 16 * 1024 * 1024) {
        self.directory = directory
        self.maxFileBytes = maxFileBytes
        self.stageHook = nil
        self.readEntry = { dirp in Darwin.readdir(dirp) }
    }

    init(directory: URL, maxFileBytes: Int = 16 * 1024 * 1024, stageHook: (@Sendable (Stage) -> Void)?) {
        self.directory = directory
        self.maxFileBytes = maxFileBytes
        self.stageHook = stageHook
        self.readEntry = { dirp in Darwin.readdir(dirp) }
    }

    init(
        directory: URL,
        maxFileBytes: Int = 16 * 1024 * 1024,
        stageHook: (@Sendable (Stage) -> Void)?,
        readEntry: @escaping @Sendable (UnsafeMutablePointer<DIR>) -> UnsafeMutablePointer<dirent>?
    ) {
        self.directory = directory
        self.maxFileBytes = maxFileBytes
        self.stageHook = stageHook
        self.readEntry = readEntry
    }

    public func read(span: HistorySpan, now: Date) -> UsageHistoryRead {
        // 1. Folder opening:
        // Open with O_RDONLY | O_DIRECTORY | O_NOFOLLOW.
        // O_NOFOLLOW ensures that symbolic links at the directory root are rejected (yielding ELOOP),
        // preventing directory redirection. O_DIRECTORY verifies the path is an actual directory (ENOTDIR).
        // ENOENT indicates the directory does not exist yet (.missing).
        let dirfd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if dirfd < 0 {
            let err = errno
            if err == ENOENT {
                return UsageHistoryRead(
                    folder: .missing,
                    hasRecording: false,
                    samples: [],
                    recordingStartedAt: nil,
                    skippedLines: 0,
                    unreadableFiles: 0
                )
            } else {
                return UsageHistoryRead(
                    folder: .unreadable,
                    hasRecording: false,
                    samples: [],
                    recordingStartedAt: nil,
                    skippedLines: 0,
                    unreadableFiles: 0
                )
            }
        }
        defer { close(dirfd) }

        stageHook?(.directoryOpened)

        // 2. Listing:
        // Use dup(dirfd) so closedir(dirp) closes the duplicate descriptor while dirfd
        // remains open for subsequent openat/fstatat calls.
        let dupFd = dup(dirfd)
        if dupFd < 0 {
            return UsageHistoryRead(
                folder: .unreadable,
                hasRecording: false,
                samples: [],
                recordingStartedAt: nil,
                skippedLines: 0,
                unreadableFiles: 0
            )
        }
        guard let dirp = fdopendir(dupFd) else {
            close(dupFd)
            return UsageHistoryRead(
                folder: .unreadable,
                hasRecording: false,
                samples: [],
                recordingStartedAt: nil,
                skippedLines: 0,
                unreadableFiles: 0
            )
        }
        defer { closedir(dirp) }

        var listedDayFiles: [String] = []
        while true {
            errno = 0
            guard let entry = readEntry(dirp) else {
                guard errno == 0 else {
                    return UsageHistoryRead(
                        folder: .unreadable,
                        hasRecording: false,
                        samples: [],
                        recordingStartedAt: nil,
                        skippedLines: 0,
                        unreadableFiles: 0
                    )
                }
                break
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { ptr in
                let cStr = ptr.baseAddress!.assumingMemoryBound(to: CChar.self)
                return String(cString: cStr)
            }
            let range = NSRange(location: 0, length: (name as NSString).length)
            if FileUsageSampleLog.dayRegex.firstMatch(in: name, options: [], range: range) != nil {
                listedDayFiles.append(name)
            }
        }

        stageHook?(.listed)

        // 3. Which files to open:
        // Span covers UTC days from the day of (now - span.duration) through the day of now, inclusive.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        let start = now.addingTimeInterval(-span.duration)
        let startDay = calendar.startOfDay(for: start)
        let nowDay = calendar.startOfDay(for: now)

        var spanDayStrings = Set<String>()
        var spanDayFilesOrdered: [String] = []
        var currentDay = startDay
        while currentDay <= nowDay {
            let dayStr = FileUsageSampleLog.dayFormatter.string(from: currentDay)
            let fileName = "samples-\(dayStr).jsonl"
            spanDayStrings.insert(fileName)
            spanDayFilesOrdered.append(fileName)
            guard let nextDay = calendar.date(byAdding: .day, value: 1, to: currentDay) else { break }
            currentDay = nextDay
        }

        let todayFileName = "samples-\(FileUsageSampleLog.dayFormatter.string(from: now)).jsonl"
        let listedDaySet = Set(listedDayFiles)
        let filesToOpen = spanDayFilesOrdered.filter { listedDaySet.contains($0) }

        var unreadableFiles = 0
        var skippedLines = 0
        var allDecodedSamples: [UsageSample] = []
        var samplesByFile: [String: [UsageSample]] = [:]

        let decoder = CacheCoding.decoder()

        // 4. Opening span files:
        // Use openat with O_RDONLY | O_NOFOLLOW | O_NONBLOCK:
        // - openat operates relative to dirfd, immune to path renaming outside dirfd.
        // - O_NOFOLLOW rejects any symbolic link swapped into the directory.
        // - O_NONBLOCK prevents unbounded blocking if a file was swapped to a FIFO.
        for fileName in filesToOpen {
            let fileFd = openat(dirfd, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            if fileFd < 0 {
                let err = errno
                if err == ENOENT {
                    // File pruned after listing; skipped and not counted as unreadable.
                    continue
                } else {
                    unreadableFiles += 1
                    continue
                }
            }

            func processFile() {
                defer { close(fileFd) }

                // fstat verifies S_IFREG, ensuring non-regular files (FIFOs, sockets, dirs) are rejected,
                // and bounds the file size against maxFileBytes to prevent excessive memory allocation.
                var st = stat()
                guard fstat(fileFd, &st) == 0 else {
                    unreadableFiles += 1
                    return
                }

                stageHook?(.fileStatted(fileName))

                guard (st.st_mode & S_IFMT) == S_IFREG else {
                    unreadableFiles += 1
                    return
                }

                guard st.st_size >= 0 && st.st_size <= maxFileBytes else {
                    unreadableFiles += 1
                    return
                }

                let fileSize = Int(st.st_size)
                var data = Data(count: fileSize)
                var bytesRead = 0
                var readFailed = false

                // pread loop: read exactly st_size bytes. An early return of 0 indicates the file
                // shrank while reading; in that case or on error, discard all content from this file.
                while bytesRead < fileSize {
                    let toRead = fileSize - bytesRead
                    let n = data.withUnsafeMutableBytes { (rawBuf: UnsafeMutableRawBufferPointer) -> Int in
                        let ptr = rawBuf.baseAddress!.advanced(by: bytesRead)
                        return pread(fileFd, ptr, toRead, off_t(bytesRead))
                    }
                    if n < 0 {
                        if errno == EINTR { continue }
                        readFailed = true
                        break
                    } else if n == 0 {
                        readFailed = true
                        break
                    } else {
                        bytesRead += n
                    }
                }

                if readFailed {
                    unreadableFiles += 1
                    return
                }

                // 5. Lines:
                // Split on 0x0A, ignoring empty lines. If the file does not end in 0x0A:
                // - In today's file, writer may be appending in-flight; ignore final fragment without counting.
                // - In older files, append is impossible; count unterminated final fragment as skipped.
                let isToday = (fileName == todayFileName)
                var lineSlices: [Data] = []
                var lineStart = data.startIndex
                for i in data.indices {
                    if data[i] == 0x0A {
                        if i > lineStart {
                            lineSlices.append(data[lineStart..<i])
                        }
                        lineStart = data.index(after: i)
                    }
                }

                if lineStart < data.endIndex {
                    if !isToday {
                        skippedLines += 1
                    }
                }

                for line in lineSlices {
                    do {
                        let sample = try decoder.decode(UsageSample.self, from: line)
                        guard sample.v == 1 else {
                            skippedLines += 1
                            continue
                        }
                        if sample.outcome == UsageSample.liveOutcome {
                            guard let snap = sample.snapshot, snap.provider == sample.provider else {
                                skippedLines += 1
                                continue
                            }
                        } else if let snap = sample.snapshot {
                            guard snap.provider == sample.provider else {
                                skippedLines += 1
                                continue
                            }
                        }
                        allDecodedSamples.append(sample)
                        samplesByFile[fileName, default: []].append(sample)
                    } catch {
                        skippedLines += 1
                        continue
                    }
                }
            }

            processFile()
        }

        // 6. Span filter: keep start <= t <= now
        let filteredSamples = allDecodedSamples.filter { $0.t >= start && $0.t <= now }

        // 7. hasRecording:
        // True if any valid sample was decoded from a span file (before span filter),
        // or if any listed day file outside span days is a regular non-empty file.
        var hasRecording = !allDecodedSamples.isEmpty
        if !hasRecording {
            for name in listedDayFiles {
                if !spanDayStrings.contains(name) {
                    var st = stat()
                    if fstatat(dirfd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                        if (st.st_mode & S_IFMT) == S_IFREG && st.st_size > 0 {
                            hasRecording = true
                            break
                        }
                    }
                }
            }
        }

        // 8. recordingStartedAt:
        // Smallest sample t in the oldest day file in the listing, provided that oldest file is in span.
        var recordingStartedAt: Date? = nil
        if let oldestDayFile = listedDayFiles.min() {
            if spanDayStrings.contains(oldestDayFile) {
                let samplesInOldest = samplesByFile[oldestDayFile] ?? []
                recordingStartedAt = samplesInOldest.map(\.t).min()
            }
        }

        return UsageHistoryRead(
            folder: .present,
            hasRecording: hasRecording,
            samples: filteredSamples,
            recordingStartedAt: recordingStartedAt,
            skippedLines: skippedLines,
            unreadableFiles: unreadableFiles
        )
    }
}
