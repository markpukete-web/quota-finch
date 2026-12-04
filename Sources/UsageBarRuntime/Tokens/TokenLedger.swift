import Darwin
import Foundation
import UsageBarDomain
import os

/// Reads the three tools' local logs into tokens per local day. It reads files only: no network, no process, and no
/// model session. A file whose identity is unchanged since the last read is not opened again, so after the first read
/// only the files a tool has written to are read. Claude Code and Codex files not in the cache are read `fileWidth` at a
/// time: on Mark's Mac on 16 Nov the first read of all three took 37.3 s one at a time and 13.8 s four at a time
/// (`scratch/tokens-speed-memory-2026-11-16/MATRIX.md` A1, `run-log.txt` A5).
public actor TokenLedger {
    /// What one error means for the file that threw it.
    enum ErrorClass: Equatable, Sendable {
        case gone                       // removed after it was listed: not a failure
        case failure(TokenFailureKind)
    }

    private struct Cached<Value> {
        let key: FileGeneration
        let value: Value
    }

    private enum Outcome<Value> {
        case value(Value)
        case gone
        case failed(TokenFileFailure)
    }

    private let home: URL
    private let diagnostics: (any RuntimeDiagnostics)?
    private let onFileRead: (@Sendable (URL) -> Void)?
    private let onRootListed: (@Sendable (URL) -> Void)?
    private let maxCalls: Int
    private let fileWidth: Int

    private var claudeCache: [String: Cached<[ClaudeKeyedReply]>] = [:]
    private var codexCache: [String: Cached<CodexFileRead>] = [:]
    private var antigravityCache: [String: AntigravityDatabaseRead] = [:]
    /// Each failing file's identity when its failure was last logged, so a failure is logged once per change.
    private var loggedFailures: [String: FailureKey] = [:]

    /// What a failure was logged against. For Antigravity that is the database with its -wal: agy writes to the -wal
    /// and leaves the database file alone until a checkpoint, so a new failure there kept the old one's key (Codex F3,
    /// 13 Nov).
    private enum FailureKey: Equatable {
        case file(FileGeneration?)
        case database(AntigravityGeneration?)
    }

    public init(home: URL, diagnostics: (any RuntimeDiagnostics)? = nil, fileWidth: Int = 1) {
        self.init(home: home, diagnostics: diagnostics, onFileRead: nil, onRootListed: nil,
                  maxCalls: TokenCounts.maxCallsPerRead, fileWidth: fileWidth)
    }

    /// 4 only when the system allocator keeps no freed large blocks. Each file's read frees large line buffers, and four
    /// at once left 474 MiB of footprint with 39 MiB live, against 346 MiB one at a time. With `MallocLargeCache=0` four
    /// at once left 51 MiB (16 Nov, `run-log.txt` A7, A5; `MATRIX.md` A1). `build.sh` sets it through `LSEnvironment`,
    /// which a launch from outside LaunchServices does not get. Width 8 saved only 0.6 s more (A6), on a shared machine.
    static func fileWidth(environment: [String: String]) -> Int {
        environment["MallocLargeCache"] == "0" ? 4 : 1
    }

    /// `onFileRead` runs just before a file is read and `onRootListed` after each Codex root is walked. Both only
    /// observe. Tests use them to move files at the worst moments. A test may lower `maxCalls`, never raise it.
    init(
        home: URL,
        diagnostics: (any RuntimeDiagnostics)?,
        onFileRead: (@Sendable (URL) -> Void)?,
        onRootListed: (@Sendable (URL) -> Void)?,
        maxCalls: Int,
        fileWidth: Int = 1
    ) {
        precondition(maxCalls <= TokenCounts.maxCallsPerRead, "the call budget keeps the sums below Int.max")
        precondition(fileWidth >= 1, "at least one file at a time")
        self.home = home
        self.diagnostics = diagnostics
        self.onFileRead = onFileRead
        self.onRootListed = onRootListed
        self.maxCalls = maxCalls
        self.fileWidth = fileWidth
    }

    /// Every result is merged and bucketed again with `calendar`, so nothing cached depends on the time zone.
    public func read(calendar: Calendar) -> [ProviderID: TokenLogRead] {
        [.claude: readClaude(calendar), .codex: readCodex(calendar), .antigravity: readAntigravity(calendar)]
    }

    // MARK: Claude Code

    private func readClaude(_ calendar: Calendar) -> TokenLogRead {
        let files: [TokenFile]
        switch Self.list({ try ClaudeCodeTokenLog.files(root: home.appendingPathComponent(".claude/projects")) }) {
        case .success(let listed): files = listed
        case .failure(let error): return Self.rootRead(error)
        }
        var replies: [[ClaudeKeyedReply]] = []
        var failures: [TokenFileFailure] = []
        // Claude Code never moves its files, so a file gone when opened was removed and drops out. It adds files
        // whenever a subagent starts, so Codex's stable listing would keep failing here (Codex C1 check, 13 Nov).
        let outcomes = readAll(files, provider: .claude, cache: &claudeCache) { try ClaudeCodeTokenLog.replies(in: $0) }
        for outcome in outcomes {
            switch outcome {
            case .value(let fileReplies): replies.append(fileReplies)
            case .gone: break
            case .failed(let failure): failures.append(failure)
            }
        }
        Self.prune(&claudeCache, to: files)
        let calls = replies.reduce(0) { $0 + $1.count }
        guard calls <= maxCalls else { return .tooManyCalls(count: calls) }
        return .read(TokenLog(days: ClaudeCodeTokenLog.merge(replies, calendar: calendar), failures: failures,
                              undatedTokens: 0))
    }

    // MARK: Codex

    /// Codex renames a session between `X.jsonl` and `X.jsonl.zst`, and between `sessions` and `archived_sessions`
    /// (`compression.rs:947-972`, `thread-store/src/local/archive_thread.rs:119`, `unarchive_thread.rs:155`). A rename
    /// changes both folders, so an attempt stands only when the listings before and after its reads are equal. Codex's
    /// check found a 150-token session read as 0 or 250 without this (CODEX-PLAN-V31-CHECK.md, C1).
    private func readCodex(_ calendar: Calendar) -> TokenLogRead {
        let codexHome = home.appendingPathComponent(".codex")
        let onRootListed = self.onRootListed
        let listing = { try CodexTokenLog.listing(codexHome: codexHome, onRootListed: onRootListed) }
        for _ in 0..<3 {
            let before: TokenListing
            switch Self.list(listing) {
            case .success(let listed): before = listed
            case .failure(let error): return Self.rootRead(error)
            }
            var reads: [CodexFileRead] = []
            var readFiles: [TokenFile] = []
            var failures: [TokenFileFailure] = []
            let outcomes = readAll(before.files, provider: .codex, cache: &codexCache) { try CodexTokenLog.read($0) }
            for (file, outcome) in zip(before.files, outcomes) {
                switch outcome {
                case .value(let fileRead):
                    reads.append(fileRead)
                    readFiles.append(file)
                case .gone: break   // its folder changed, so the second listing differs and the attempt is repeated
                case .failed(let failure): failures.append(failure)
                }
            }
            switch Self.list(listing) {
            case .success(let after) where after == before: break
            case .success: continue
            case .failure(let error): return Self.rootRead(error)
            }
            Self.prune(&codexCache, to: before.files)
            let calls = reads.reduce(0) { $0 + $1.rises.count + $1.receipts.count }
            guard calls <= maxCalls else { return .tooManyCalls(count: calls) }
            let merged = CodexTokenLog.merge(reads, calendar: calendar)
            for index in merged.conflictedFiles {
                let file = readFiles[index]
                failures.append(fail(file, provider: .codex, kind: .unexpectedFormat,
                                     reason: "conflicting copies of a receipt",
                                     key: .file(Self.generation(of: file.url.path))))
            }
            return .read(TokenLog(days: merged.days, failures: failures, undatedTokens: 0))
        }
        return .changedWhileReading
    }

    // MARK: Antigravity

    private func readAntigravity(_ calendar: Calendar) -> TokenLogRead {
        let files: [TokenFile]
        switch Self.list({ try AntigravityTokenLog.databases(geminiHome: home.appendingPathComponent(".gemini")) }) {
        case .success(let listed): files = listed
        case .failure(let error): return Self.rootRead(error)
        }
        var reads: [AntigravityDatabaseRead] = []
        var failures: [TokenFileFailure] = []
        for file in files {
            let path = file.url.path
            // The cached read carries the generation it copied. A fresh lstat of the database and its -wal decides.
            let current = Self.antigravityGeneration(of: path)
            if let current, let cached = antigravityCache[path], cached.generation == current {
                reads.append(cached)
                continue
            }
            onFileRead?(file.url)
            do {
                let databaseRead = try autoreleasepool { try AntigravityTokenLog.read(database: file) }
                antigravityCache[path] = databaseRead
                loggedFailures[path] = nil
                reads.append(databaseRead)
            } catch {
                antigravityCache[path] = nil
                // agy never moves its databases, so one gone when copied was removed and drops out.
                if case .failure(let kind) = Self.classify(error) {
                    failures.append(fail(file, provider: .antigravity, kind: kind, reason: String(describing: error),
                                         key: .database(current)))
                }
            }
        }
        let listed = Set(files.map(\.url.path))
        antigravityCache = antigravityCache.filter { listed.contains($0.key) }
        let calls = reads.reduce(0) { $0 + $1.rows.count + $1.undated.count }
        guard calls <= maxCalls else { return .tooManyCalls(count: calls) }
        let undated = reads.reduce(0) { sum, databaseRead in databaseRead.undated.reduce(sum) { $0 + $1.total } }
        return .read(TokenLog(days: TokenDays.bucket(reads.flatMap(\.rows), calendar: calendar), failures: failures,
                              undatedTokens: undated))
    }

    // MARK: shared

    /// JSONL files through the cache, one outcome per file in the order given. Each key is taken before its file is
    /// read, so a line appended during the read changes the key for next time. The files not cached are read on up to
    /// `fileWidth` threads. Their results are applied in the order given, never in the order they finish: the merges
    /// depend on it (Claude Code's later copy on a tie, Codex's conflicted file indexes).
    private func readAll<Value: Sendable>(
        _ files: [TokenFile],
        provider: ProviderID,
        cache: inout [String: Cached<Value>],
        _ body: @Sendable (TokenFile) throws -> Value
    ) -> [Outcome<Value>] {
        let keys = files.map { Self.generation(of: $0.url.path) }
        var outcomes = [Outcome<Value>?](repeating: nil, count: files.count)
        var toRead: [Int] = []
        for index in files.indices {
            if let key = keys[index], let cached = cache[files[index].url.path], cached.key == key {
                outcomes[index] = .value(cached.value)
            } else {
                toRead.append(index)
            }
        }
        let results = readConcurrently(toRead.map { files[$0] }, body)
        for (index, result) in zip(toRead, results) {
            let file = files[index]
            let path = file.url.path
            switch result {
            case .success(let value):
                cache[path] = keys[index].map { Cached(key: $0, value: value) }
                loggedFailures[path] = nil
                outcomes[index] = .value(value)
            case .failure(let error):
                cache[path] = nil
                switch Self.classify(error) {
                case .gone:
                    outcomes[index] = .gone
                case .failure(let kind):
                    outcomes[index] = .failed(fail(file, provider: provider, kind: kind, reason: String(describing: error),
                                                   key: .file(keys[index])))
                }
            }
        }
        return outcomes.map { outcome in
            guard let outcome else { preconditionFailure("every file is either cached or read") }
            return outcome
        }
    }

    /// Each file is read inside its own autorelease pool: without one, every parsed line's objects lived until the whole
    /// read ended, and the first read peaked at 1,452 MiB (CHECKPOINT-TIMING.md). This blocks the actor's thread until
    /// the last file ends, as the one-at-a-time read did. The other threads come from Dispatch at the caller's priority.
    private func readConcurrently<Value: Sendable>(
        _ files: [TokenFile],
        _ body: @Sendable (TokenFile) throws -> Value
    ) -> [Result<Value, any Error>] {
        let onFileRead = self.onFileRead
        let state = OSAllocatedUnfairLock(initialState: (next: 0, results: [Int: Result<Value, any Error>]()))
        DispatchQueue.concurrentPerform(iterations: min(fileWidth, files.count)) { _ in
            while true {
                let index = state.withLock { state in
                    defer { state.next += 1 }
                    return state.next
                }
                guard index < files.count else { return }
                onFileRead?(files[index].url)
                let result = Result { try autoreleasepool { try body(files[index]) } }
                state.withLock { $0.results[index] = result }
            }
        }
        return state.withLock { state in
            files.indices.map { index in
                guard let result = state.results[index] else { preconditionFailure("file \(index) was not read") }
                return result
            }
        }
    }

    /// A failure is not cached, so the file is read again next time. It is logged once per change of the file.
    private func fail(_ file: TokenFile, provider: ProviderID, kind: TokenFailureKind, reason: String,
                      key: FailureKey) -> TokenFileFailure {
        let failure = TokenFileFailure(file: file.url.lastPathComponent, kind: kind, reason: reason)
        let path = file.url.path
        if loggedFailures[path] != key {
            loggedFailures[path] = key
            diagnostics?.logInfo("tokens: \(provider.rawValue) \(failure.file) \(kind.rawValue): \(reason)")
        }
        return failure
    }

    /// Every error a reader throws, mapped to what it means. Only a missing file means gone: a copy that fails with
    /// ENOENT is a failed read, because the database itself was there (Codex R1).
    static func classify(_ error: any Error) -> ErrorClass {
        switch error {
        case let error as LogLineError:
            switch error {
            case .open(errno: ENOENT): return .gone
            case .open(errno: ELOOP), .notRegularFile: return .failure(.unsafe)
            case .open, .read: return .failure(.unreadable)
            case .zstd(code: 16), .zstdOutputLimit: return .failure(.tooLarge)   // 16: the frame's window is too large
            case .zstd, .zstdTruncated: return .failure(.unexpectedFormat)
            case .zstdContext, .zstdParameter: return .failure(.unreadable)
            }
        case is TokenLineError:
            return .failure(.unexpectedFormat)
        case let error as AntigravityTokenError:
            switch error {
            case .databaseGone: return .gone
            case .unsafeFile: return .failure(.unsafe)
            case .copy: return .failure(.unreadable)
            case .changedDuringCopy: return .failure(.changedWhileReading)
            case .sqlite: return .failure(.database)
            case .row: return .failure(.unexpectedFormat)
            }
        default:
            return .failure(.unreadable)
        }
    }

    /// The listing functions throw only `TokenRootError` (`TokenFolder.listing`, `CodexTokenLog.listing`,
    /// `AntigravityTokenLog.databases`), so anything else is a programming error.
    private static func list<T>(_ body: () throws -> T) -> Result<T, TokenRootError> {
        do {
            return .success(try body())
        } catch let error as TokenRootError {
            return .failure(error)
        } catch {
            preconditionFailure("a token listing threw \(error)")
        }
    }

    private static func rootRead(_ error: TokenRootError) -> TokenLogRead {
        switch error {
        case .missing: return .noLogs
        case .unreadable(let errno): return .unreadable(errno: errno)
        }
    }

    private static func prune<Value>(_ cache: inout [String: Cached<Value>], to files: [TokenFile]) {
        let listed = Set(files.map(\.url.path))
        cache = cache.filter { listed.contains($0.key) }
    }

    private static func generation(of path: String) -> FileGeneration? {
        var st = stat()
        return lstat(path, &st) == 0 ? FileGeneration(st) : nil
    }

    /// nil unless both are known. Only ENOENT means no -wal. Any other lstat failure left the -wal unknown, and taking
    /// that for no -wal let a cached count stand for a changed database (Codex F2, 13 Nov). With nil the reader runs,
    /// and it reports that failure.
    static func antigravityGeneration(of path: String) -> AntigravityGeneration? {
        guard let database = generation(of: path) else { return nil }
        var st = stat()
        if lstat(path + "-wal", &st) == 0 { return AntigravityGeneration(database: database, wal: FileGeneration(st)) }
        return errno == ENOENT ? AntigravityGeneration(database: database, wal: nil) : nil
    }
}
