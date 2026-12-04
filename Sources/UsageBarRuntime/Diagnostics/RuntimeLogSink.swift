import Foundation
import UsageBarDomain

public final class RuntimeLogSink: RuntimeDiagnostics, @unchecked Sendable {
    private let logFileURL: URL
    private let clock: any WallClock
    private let lock = NSLock()
    private let dateFormatter: ISO8601DateFormatter

    public init(
        logFileURL: URL,
        clock: any WallClock = SystemWallClock()
    ) {
        self.logFileURL = logFileURL
        self.clock = clock

        let df = ISO8601DateFormatter()
        df.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.dateFormatter = df

        self.ensureLogFileReady()
        self.writeLine("[STARTUP] UsageBar multi-provider runtime initialized")
    }

    private func ensureLogFileReady() {
        let dir = logFileURL.deletingLastPathComponent()
        try? SecureFileStore.prepareDirectory(dir)

        if !FileManager.default.fileExists(atPath: logFileURL.path) {
            FileManager.default.createFile(
                atPath: logFileURL.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            )
        } else {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFileURL.path)
        }
    }

    public func record(_ event: CoordinatorDiagnosticEvent) {
        let timestamp = dateFormatter.string(from: clock.now)
        let line: String

        switch event {
        case .failure(let provider, let reason, let detail):
            if let detail = detail.flatMap(Self.sanitizeLogDetail), !detail.isEmpty {
                line = "[\(timestamp)] [FAILURE] provider=\(provider.rawValue) reason=\(reason.rawValue) detail=\"\(detail)\"\n"
            } else {
                line = "[\(timestamp)] [FAILURE] provider=\(provider.rawValue) reason=\(reason.rawValue)\n"
            }
        case .rateLimited(let provider, let until):
            let untilStr = dateFormatter.string(from: until)
            line = "[\(timestamp)] [RATE_LIMIT] provider=\(provider.rawValue) until=\(untilStr)\n"
        case .automaticReadAdmission(let provider, let intent, let allowed):
            let intentStr: String
            switch intent {
            case .scheduled: intentStr = "scheduled"
            case .wake: intentStr = "wake"
            case .userInitiated: intentStr = "userInitiated"
            }
            let actionStr = allowed ? "admitted" : "deferred"
            line = "[\(timestamp)] [AUTO_READ] provider=\(provider.rawValue) intent=\(intentStr) action=\(actionStr)\n"
        }

        writeRaw(line)
    }

    public static let maxDetailBytes = 512
    public static var maxDetailLength: Int { maxDetailBytes }

    public static func sanitizeLogDetail(_ detail: String) -> String? {
        // 1. Flatten newlines and tabs to space so multiline messages stay on one line
        var cleaned = detail.components(separatedBy: .newlines).joined(separator: " ")
        cleaned = cleaned.replacingOccurrences(of: "\t", with: " ")

        // 2. Strip ANSI escape sequences (CSI and Fe escape sequences)
        cleaned = cleaned.replacingOccurrences(
            of: #"\x1B(?:[@-Z\\-_]|\[[0-?]*[ -/]*[@-~])"#,
            with: "",
            options: .regularExpression
        )

        // 3. Strip all Unicode control (Cc) and format (Cf) characters, plus DEL (0x7F)
        var filteredScalars = String.UnicodeScalarView()
        for scalar in cleaned.unicodeScalars {
            let cat = scalar.properties.generalCategory
            if cat == .control || cat == .format || scalar.value == 0x7F {
                continue
            }
            filteredScalars.append(scalar)
        }
        cleaned = String(filteredScalars).trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }

        // 4. Redact secrets in order: Bearer, Anthropic keys, quoted values (consuming whole value to matching quote), then unquoted
        let secretPatterns: [(pattern: String, replacement: String)] = [
            (#"(?i)bearer\s+[A-Za-z0-9_\-\.\+\/=~]+"#, "Bearer [REDACTED]"),
            (#"sk-ant-[A-Za-z0-9_\-\.\+\/=~]+"#, "[REDACTED]"),
            (#"(?i)(token|csrf|secret|password|credential)\s*[:=]\s*"[^"\\]*(?:\\.[^"\\]*)*""#, "$1=[REDACTED]"),
            (#"(?i)(token|csrf|secret|password|credential)\s*[:=]\s*'[^'\\]*(?:\\.[^'\\]*)*'"#, "$1=[REDACTED]"),
            (#"(?i)(token|csrf|secret|password|credential)\s*[:=]\s*([^\s"'`<>(){}\[\]]+)"#, "$1=[REDACTED]")
        ]
        for (pattern, replacement) in secretPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
                cleaned = regex.stringByReplacingMatches(in: cleaned, range: range, withTemplate: replacement)
            }
        }

        // 5. Complete escaping for detail="..." format: backslashes first, then quotes
        cleaned = cleaned.replacingOccurrences(of: "\\", with: "\\\\")
        cleaned = cleaned.replacingOccurrences(of: "\"", with: "\\\"")

        // 6. Length bound in UTF-8 bytes with visible truncation marker, without splitting scalars
        let marker = "… [truncated]"
        if cleaned.utf8.count > maxDetailBytes {
            let maxPrefixBytes = max(0, maxDetailBytes - marker.utf8.count)
            var byteCount = 0
            var prefixScalars = String.UnicodeScalarView()
            for scalar in cleaned.unicodeScalars {
                let w = scalar.utf8.count
                if byteCount + w > maxPrefixBytes {
                    break
                }
                prefixScalars.append(scalar)
                byteCount += w
            }
            var truncated = String(prefixScalars)
            var slashCount = 0
            for char in truncated.reversed() {
                if char == "\\" {
                    slashCount += 1
                } else {
                    break
                }
            }
            if slashCount % 2 != 0 {
                truncated.removeLast()
            }
            cleaned = truncated + marker
        }

        return cleaned
    }

    public func logInfo(_ message: String) {
        let timestamp = dateFormatter.string(from: clock.now)
        let line = "[\(timestamp)] [INFO] \(message)\n"
        writeRaw(line)
    }

    private func writeLine(_ message: String) {
        let timestamp = dateFormatter.string(from: clock.now)
        let line = "[\(timestamp)] \(message)\n"
        writeRaw(line)
    }

    private func writeRaw(_ string: String) {
        lock.lock()
        defer { lock.unlock() }

        guard let data = string.data(using: .utf8) else { return }

        if let handle = try? FileHandle(forWritingTo: logFileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }
}
