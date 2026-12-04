import Foundation
import UsageBarDomain

/// One Claude Code reply id, compared by its UTF-8 bytes.
///
/// Up to 32 bytes sit inline with no heap allocation. On 14 Nov 2026 every id in Mark's logs but 21 was 28 bytes
/// (`scratch/memory-2026-11-14/id-lengths.txt`), and two `String` ids per reply had left about 239,000 small heap
/// strings in the app. Byte equality also keeps "msg_K" and "msg_\u{212A}" (Kelvin sign) apart: Swift's `String`
/// treats them as equal, and `reference-days.py` counts them as two replies.
enum ReplyID: Hashable, Sendable {
    case inline(UInt64, UInt64, UInt64, UInt64, count: UInt8)
    case bytes([UInt8])

    init(_ id: String) {
        let utf8 = id.utf8
        guard utf8.count <= 32 else {
            self = .bytes(Array(utf8))
            return
        }
        var words: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
        withUnsafeMutableBytes(of: &words) { raw in
            for (offset, byte) in utf8.enumerated() {
                raw[offset] = byte
            }
        }
        self = .inline(words.0, words.1, words.2, words.3, count: UInt8(utf8.count))
    }
}

struct ClaudeReplyKey: Hashable, Sendable {
    let messageID: ReplyID
    let requestID: ReplyID?

    init(messageID: String, requestID: String?) {
        self.messageID = ReplyID(messageID)
        self.requestID = requestID.map(ReplyID.init)
    }
}

struct ClaudeKeyedReply: Equatable, Sendable {
    let key: ClaudeReplyKey
    let reply: DatedCounts
}

enum ClaudeCodeTokenLog {
    private static let usageMarker = Data("\"usage\"".utf8)

    static func files(root: URL) throws -> [TokenFile] {
        try TokenFolder.regularFiles(in: root, recursive: true).filter {
            $0.url.lastPathComponent.hasSuffix(".jsonl")
        }
    }

    static func replies(in file: TokenFile) throws -> [ClaudeKeyedReply] {
        let formatter = TokenFolder.makeTimestampFormatter()
        var lineNumber = 0
        var results: [ClaudeKeyedReply] = []

        try LogLines.forEach(plainFile: file.url, under: file.root) { lineData in
            lineNumber += 1
            guard lineData.range(of: usageMarker) != nil else { return }

            let rootObject = try TokenFolder.parseValidatedJSONObject(lineData: lineData, lineNumber: lineNumber)
            guard let messageObject = rootObject["message"] as? [String: Any],
                  let usageAny = messageObject["usage"] else {
                return
            }

            guard let usageObject = usageAny as? [String: Any] else {
                throw TokenLineError.malformed(line: lineNumber, reason: "message.usage is not an object")
            }
            guard let messageID = messageObject["id"] as? String else {
                throw TokenLineError.malformed(line: lineNumber, reason: "message.id is not a string")
            }
            let requestID: String?
            if let rawRequestID = rootObject["requestId"] {
                guard let reqString = rawRequestID as? String else {
                    throw TokenLineError.malformed(line: lineNumber, reason: "requestId is not a string")
                }
                requestID = reqString
            } else {
                requestID = nil
            }
            guard let timestampString = rootObject["timestamp"] as? String,
                  let timestamp = formatter.date(from: timestampString) else {
                throw TokenLineError.malformed(line: lineNumber, reason: "invalid timestamp")
            }

            var input = try requiredCount(usageObject, key: "input_tokens", line: lineNumber)
            let cacheWrite = try requiredCount(usageObject, key: "cache_creation_input_tokens", line: lineNumber)
            let cacheRead = try requiredCount(usageObject, key: "cache_read_input_tokens", line: lineNumber)
            var output = try requiredCount(usageObject, key: "output_tokens", line: lineNumber)

            if let iterationsAny = usageObject["iterations"], !(iterationsAny is NSNull) {
                guard let iterations = iterationsAny as? [Any] else {
                    throw TokenLineError.malformed(line: lineNumber, reason: "usage.iterations is not an array")
                }
                for itemAny in iterations {
                    guard let item = itemAny as? [String: Any] else {
                        throw TokenLineError.malformed(line: lineNumber, reason: "usage.iterations item is not an object")
                    }
                    if (item["type"] as? String) == "advisor_message" {
                        let extraInput = try requiredCount(item, key: "input_tokens", line: lineNumber)
                        let extraOutput = try requiredCount(item, key: "output_tokens", line: lineNumber)
                        input += extraInput
                        guard input <= TokenCounts.maxPerCall else {
                            throw TokenLineError.malformed(line: lineNumber, reason: "combined input_tokens exceeds limit")
                        }
                        output += extraOutput
                        guard output <= TokenCounts.maxPerCall else {
                            throw TokenLineError.malformed(line: lineNumber, reason: "combined output_tokens exceeds limit")
                        }
                    }
                }
            }

            let counts = TokenCounts(
                input: input,
                cacheWrite: cacheWrite,
                cacheRead: cacheRead,
                output: output,
                unsplit: 0
            )
            let keyed = ClaudeKeyedReply(
                key: ClaudeReplyKey(messageID: messageID, requestID: requestID),
                reply: DatedCounts(at: timestamp, counts: counts)
            )
            results.append(keyed)
        }

        return results
    }

    static func merge(_ perFile: [[ClaudeKeyedReply]], calendar: Calendar) -> [Date: TokenCounts] {
        var kept: [ClaudeReplyKey: DatedCounts] = [:]
        for fileReplies in perFile {
            for entry in fileReplies {
                if let existing = kept[entry.key] {
                    if entry.reply.at >= existing.at {
                        kept[entry.key] = entry.reply
                    }
                } else {
                    kept[entry.key] = entry.reply
                }
            }
        }
        return TokenDays.bucket(Array(kept.values), calendar: calendar)
    }

    private static func requiredCount(_ object: [String: Any], key: String, line: Int) throws -> Int {
        guard let count = TokenFolder.wholeNumber(object[key], max: TokenCounts.maxPerCall) else {
            throw TokenLineError.malformed(line: line, reason: "invalid \(key)")
        }
        return count
    }
}
