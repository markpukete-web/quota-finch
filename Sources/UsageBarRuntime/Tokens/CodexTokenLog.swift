import Foundation
import UsageBarDomain

struct CodexReceipt: Equatable, Sendable {
    let responseID: String
    let dated: DatedCounts
}

struct CodexFileRead: Equatable, Sendable {
    let rises: [DatedCounts]
    let receipts: [CodexReceipt]
}

struct CodexMerge: Equatable, Sendable {
    let days: [Date: TokenCounts]
    let conflictedFiles: [Int]   // indexes into merge's input, ascending
}

enum CodexTokenLog {
    private static let recordMarker = Data("\"token_usage_record\"".utf8)
    private static let tokenCountMarker = Data("\"token_count\"".utf8)

    static func files(codexHome: URL) throws -> [TokenFile] {
        try listing(codexHome: codexHome).files
    }

    /// Both roots' rollout files and every folder walked. `onRootListed` runs after each root's walk. It only
    /// observes, and the ledger's tests use it to move a session between the two walks.
    static func listing(codexHome: URL, onRootListed: ((URL) -> Void)? = nil) throws -> TokenListing {
        let roots = [
            codexHome.appendingPathComponent("sessions", isDirectory: true),
            codexHome.appendingPathComponent("archived_sessions", isDirectory: true),
        ]

        var allMatching: [TokenFile] = []
        var folders: [String: FileGeneration] = [:]
        var missingCount = 0

        for root in roots {
            do {
                let listed = try TokenFolder.listing(in: root, recursive: true)
                for file in listed.files where isRolloutLog(file.url.lastPathComponent) {
                    allMatching.append(file)
                }
                folders.merge(listed.folders) { first, _ in first }
            } catch TokenRootError.missing {
                missingCount += 1
            }
            onRootListed?(root)
        }

        if missingCount == roots.count {
            throw TokenRootError.missing
        }

        let plainPaths = Set(
            allMatching
                .map(\.url.path)
                .filter { $0.hasSuffix(".jsonl") }
        )

        let deduplicated = allMatching.filter { file in
            let path = file.url.path
            if path.hasSuffix(".jsonl") {
                return true
            }
            let plainSibling = String(path.dropLast(4)) // strip ".zst" from ".jsonl.zst"
            return !plainPaths.contains(plainSibling)
        }

        return TokenListing(files: deduplicated.sorted { $0.url.path < $1.url.path }, folders: folders)
    }

    static func read(_ file: TokenFile) throws -> CodexFileRead {
        let formatter = TokenFolder.makeTimestampFormatter()
        var lineNumber = 0
        var hasRecord = false
        var previousTotal: Int?
        var rises: [DatedCounts] = []
        var receipts: [CodexReceipt] = []

        let handleLine: (Data) throws -> Void = { lineData in
            lineNumber += 1
            let hasMarker =
                lineData.range(of: recordMarker) != nil ||
                lineData.range(of: tokenCountMarker) != nil
            guard hasMarker else { return }

            let rootObject = try TokenFolder.parseValidatedJSONObject(lineData: lineData, lineNumber: lineNumber)
            guard let type = rootObject["type"] as? String else { return }

            if type == "token_usage_record" {
                let timestamp = try parseTimestamp(rootObject, formatter: formatter, line: lineNumber)
                guard let payload = rootObject["payload"] as? [String: Any] else {
                    throw TokenLineError.malformed(line: lineNumber, reason: "payload is not an object")
                }
                guard let responseID = payload["response_id"] as? String, !responseID.isEmpty else {
                    throw TokenLineError.malformed(line: lineNumber, reason: "payload.response_id is missing or empty")
                }
                guard let usage = payload["usage"] as? [String: Any] else {
                    throw TokenLineError.malformed(line: lineNumber, reason: "payload.usage is not an object")
                }
                let (counts, _) = try parseUsageBlock(usage, line: lineNumber)
                receipts.append(CodexReceipt(responseID: responseID, dated: DatedCounts(at: timestamp, counts: counts)))
                hasRecord = true
                return
            }

            if type == "event_msg",
               let payload = rootObject["payload"] as? [String: Any],
               (payload["type"] as? String) == "token_count" {
                let timestamp = try parseTimestamp(rootObject, formatter: formatter, line: lineNumber)
                guard let infoAny = payload["info"], !(infoAny is NSNull) else {
                    return
                }
                guard let info = infoAny as? [String: Any],
                      let totalUsage = info["total_token_usage"] as? [String: Any],
                      let runningTotal = TokenFolder.wholeNumber(totalUsage["total_tokens"], max: nil) else {
                    throw TokenLineError.malformed(line: lineNumber, reason: "invalid payload.info.total_token_usage")
                }

                // Measured on Mark's 933 files, 13 Nov (shape-v3facts2.txt, shape-codex-total-rule.txt).
                // Records include compaction calls that never move the running total: 258 records,
                // 61,974,905 tokens. So once a file has records, they are the source. Before records
                // start, the running total is the only source: 12 files, 65,939,889 tokens. A repeated
                // total is not a new call (1,871 events). A child session's first total includes its
                // parent's, so its own last_token_usage counts (34 files). The rule leaves out 3 rises
                // after records started, 235,795 tokens, and the view says so (Task 7).
                let isRise = previousTotal.map { runningTotal > $0 } ?? true
                if isRise && !hasRecord {
                    guard let lastUsage = info["last_token_usage"] as? [String: Any] else {
                        throw TokenLineError.malformed(line: lineNumber, reason: "missing payload.info.last_token_usage")
                    }
                    let (counts, lastTotal) = try parseUsageBlock(lastUsage, line: lineNumber)
                    if let prev = previousTotal, runningTotal - prev != lastTotal {
                        throw TokenLineError.malformed(
                            line: lineNumber,
                            reason: "running total delta differs from last_token_usage.total_tokens"
                        )
                    }
                    rises.append(DatedCounts(at: timestamp, counts: counts))
                }

                previousTotal = runningTotal
            }
        }

        if file.url.lastPathComponent.hasSuffix(".jsonl.zst") {
            try LogLines.forEach(zstdFile: file.url, under: file.root, handleLine)
        } else {
            try LogLines.forEach(plainFile: file.url, under: file.root, handleLine)
        }

        return CodexFileRead(rises: rises, receipts: receipts)
    }

    static func merge(_ perFile: [CodexFileRead], calendar: Calendar) -> CodexMerge {
        // Two passes: first identify every conflicted responseID and every file carrying one,
        // so a clean file's copy of another receipt is never dropped just because an earlier
        // conflicted file also contained it.
        var firstCopyByID: [String: DatedCounts] = [:]
        var conflictedIDs: Set<String> = []
        var fileIndexesByID: [String: [Int]] = [:]

        for fileIndex in perFile.indices {
            for receipt in perFile[fileIndex].receipts {
                fileIndexesByID[receipt.responseID, default: []].append(fileIndex)
                if let first = firstCopyByID[receipt.responseID] {
                    if first.at != receipt.dated.at || first.counts != receipt.dated.counts {
                        conflictedIDs.insert(receipt.responseID)
                    }
                } else {
                    firstCopyByID[receipt.responseID] = receipt.dated
                }
            }
        }

        var conflictedFiles: Set<Int> = []
        for id in conflictedIDs {
            for fileIndex in fileIndexesByID[id] ?? [] {
                conflictedFiles.insert(fileIndex)
            }
        }

        var keptEntries: [DatedCounts] = []
        var keptReceiptIDs: Set<String> = []
        for fileIndex in perFile.indices where !conflictedFiles.contains(fileIndex) {
            keptEntries.append(contentsOf: perFile[fileIndex].rises)
            for receipt in perFile[fileIndex].receipts {
                if keptReceiptIDs.insert(receipt.responseID).inserted {
                    keptEntries.append(receipt.dated)
                }
            }
        }

        return CodexMerge(
            days: TokenDays.bucket(keptEntries, calendar: calendar),
            conflictedFiles: conflictedFiles.sorted()
        )
    }

    private static func isRolloutLog(_ name: String) -> Bool {
        name.hasPrefix("rollout-") && (name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst"))
    }

    private static func parseTimestamp(
        _ rootObject: [String: Any],
        formatter: ISO8601DateFormatter,
        line: Int
    ) throws -> Date {
        guard let timestampString = rootObject["timestamp"] as? String,
              let date = formatter.date(from: timestampString) else {
            throw TokenLineError.malformed(line: line, reason: "invalid timestamp")
        }
        return date
    }

    private static func parseUsageBlock(
        _ usage: [String: Any],
        line: Int
    ) throws -> (counts: TokenCounts, rawTotalTokens: Int) {
        guard let inputTokens = TokenFolder.wholeNumber(usage["input_tokens"], max: TokenCounts.maxPerCall),
              let cachedTokens = TokenFolder.wholeNumber(usage["cached_input_tokens"], max: TokenCounts.maxPerCall),
              let outputTokens = TokenFolder.wholeNumber(usage["output_tokens"], max: TokenCounts.maxPerCall),
              let totalTokens = TokenFolder.wholeNumber(usage["total_tokens"], max: TokenCounts.maxPerCall) else {
            throw TokenLineError.malformed(line: line, reason: "invalid usage token counts")
        }
        guard cachedTokens <= inputTokens else {
            throw TokenLineError.malformed(line: line, reason: "cached_input_tokens exceeds input_tokens")
        }
        guard totalTokens >= inputTokens + outputTokens else {
            throw TokenLineError.malformed(line: line, reason: "total_tokens below input_tokens + output_tokens")
        }
        // cache_write_input_tokens was 0 on every record and event measured; Codex does not
        // document whether input_tokens includes it, so a non-zero value means the format changed.
        if let cacheWrite = usage["cache_write_input_tokens"] {
            guard TokenFolder.wholeNumber(cacheWrite, max: 0) == 0 else {
                throw TokenLineError.malformed(line: line, reason: "non-zero cache_write_input_tokens")
            }
        }

        let counts = TokenCounts(
            input: inputTokens - cachedTokens,
            cacheWrite: 0,
            cacheRead: cachedTokens,
            output: outputTokens,
            unsplit: totalTokens - inputTokens - outputTokens
        )
        return (counts, totalTokens)
    }
}
