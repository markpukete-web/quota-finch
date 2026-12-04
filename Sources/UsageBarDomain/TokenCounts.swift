import Foundation

public struct TokenCounts: Equatable, Sendable {
    public var input: Int       // new input: neither read from nor written to a cache
    public var cacheWrite: Int
    public var cacheRead: Int
    public var output: Int      // includes reasoning or thinking where the log counts it inside output
    public var unsplit: Int     // in the total; the log does not say which kind

    public init(
        input: Int = 0,
        cacheWrite: Int = 0,
        cacheRead: Int = 0,
        output: Int = 0,
        unsplit: Int = 0
    ) {
        self.input = input
        self.cacheWrite = cacheWrite
        self.cacheRead = cacheRead
        self.output = output
        self.unsplit = unsplit
    }

    public var total: Int {
        input + cacheWrite + cacheRead + output + unsplit
    }

    public static let zero = TokenCounts()
    public static let maxPerCall: Int = 4_294_967_295
    public static let maxCallsPerRead: Int = 100_000_000

    /// Plain `+` is safe because two limits are enforced before summing:
    /// 1. Every reader rejects any field above `maxPerCall` (4,294,967,295) as malformed
    ///    instead of clamping (largest single field measured is 1,869,927 in shape-v3facts2.txt).
    /// 2. The ledger adds up no provider whose read exceeds `maxCallsPerRead` (100,000,000) calls
    ///    across dated and undated entries, reporting `.tooManyCalls` instead (Codex R4).
    /// Any day, kind, 7-day, or 30-day sum is therefore at most
    /// 5 * 100,000,000 * 4,294,967,295 ~= 2.1 * 10^18, well below `Int.max` (~9.2 * 10^18).
    public static func + (l: TokenCounts, r: TokenCounts) -> TokenCounts {
        TokenCounts(
            input: l.input + r.input,
            cacheWrite: l.cacheWrite + r.cacheWrite,
            cacheRead: l.cacheRead + r.cacheRead,
            output: l.output + r.output,
            unsplit: l.unsplit + r.unsplit
        )
    }
}

public struct DatedCounts: Equatable, Sendable {
    public let at: Date
    public let counts: TokenCounts

    public init(at: Date, counts: TokenCounts) {
        self.at = at
        self.counts = counts
    }
}

public enum TokenFailureKind: String, CaseIterable, Sendable {
    case unreadable           // open, read or copy failed
    case unsafe               // a link, not a regular file, or another user's file
    case unexpectedFormat     // a line, row, protobuf field or zstd frame broke a rule
    case tooLarge             // decoded output or the zstd window passed its limit
    case changedWhileReading  // the database changed during each copy
    case database             // SQLite could not open or query the copy
}

public struct TokenFileFailure: Equatable, Sendable {
    public let file: String          // last path component only
    public let kind: TokenFailureKind
    public let reason: String        // the error's case and detail, for the agent log

    public init(file: String, kind: TokenFailureKind, reason: String) {
        self.file = file
        self.kind = kind
        self.reason = reason
    }
}

public struct TokenLog: Equatable, Sendable {
    public let days: [Date: TokenCounts]   // keyed by local midnight
    public let failures: [TokenFileFailure]
    public let undatedTokens: Int

    public init(days: [Date: TokenCounts], failures: [TokenFileFailure], undatedTokens: Int) {
        self.days = days
        self.failures = failures
        self.undatedTokens = undatedTokens
    }
}

public enum TokenLogRead: Equatable, Sendable {
    case noLogs                           // the tool's log folder does not exist
    case unreadable(errno: Int32)         // it exists and could not be listed
    case tooManyCalls(count: Int)         // more than maxCallsPerRead calls: not added up
    case changedWhileReading              // Codex only: its folders changed during each of 3 reads
    case read(TokenLog)
}

public struct TokenDay: Equatable, Sendable {
    public let start: Date
    public let isToday: Bool
    public let counts: TokenCounts

    public init(start: Date, isToday: Bool, counts: TokenCounts) {
        self.start = start
        self.isToday = isToday
        self.counts = counts
    }
}

public enum TokenDays {
    public static func days(
        _ log: [Date: TokenCounts],
        now: Date,
        calendar: Calendar,
        count: Int = 30
    ) -> [TokenDay] {
        precondition(count >= 1, "TokenDays.days requires count >= 1")
        let todayStart = calendar.startOfDay(for: now)
        return (0..<count).reversed().map { offset in
            let start = calendar.date(byAdding: .day, value: -offset, to: todayStart) ?? todayStart
            return TokenDay(
                start: start,
                isToday: offset == 0,
                counts: log[start] ?? .zero
            )
        }
    }

    public static func total(_ days: [TokenDay], last n: Int) -> Int {
        guard n > 0 else { return 0 }
        return days.suffix(n).reduce(0) { $0 + $1.counts.total }
    }

    public static func bucket(_ entries: [DatedCounts], calendar: Calendar) -> [Date: TokenCounts] {
        var result: [Date: TokenCounts] = [:]
        for entry in entries {
            let dayStart = calendar.startOfDay(for: entry.at)
            result[dayStart] = (result[dayStart] ?? .zero) + entry.counts
        }
        return result
    }
}
