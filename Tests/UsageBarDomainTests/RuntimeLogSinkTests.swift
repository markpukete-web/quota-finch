import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class RuntimeLogSinkTests: XCTestCase {
    private var tempDir: URL!
    private var logURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeLogSinkTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        logURL = tempDir.appendingPathComponent("test-agent.log")
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testLogSinkWritesStartupMarkerAndEvents() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)

        let sink = RuntimeLogSink(logFileURL: logURL, clock: clock)
        sink.record(.failure(.claude, reason: .transport))
        sink.record(.rateLimited(.claude, until: fixedNow.addingTimeInterval(300)))

        let content = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(content.contains("[STARTUP] UsageBar multi-provider runtime initialized"))
        XCTAssertTrue(content.contains("[FAILURE] provider=claude reason=transport"))
        XCTAssertTrue(content.contains("[RATE_LIMIT] provider=claude until="))

        let attrs = try FileManager.default.attributesOfItem(atPath: logURL.path)
        let perms = attrs[.posixPermissions] as? NSNumber
        XCTAssertEqual(perms?.intValue, 0o600)
    }

    func testLogSinkWritesFailureDetailWhenPresent() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)

        let sink = RuntimeLogSink(logFileURL: logURL, clock: clock)
        sink.record(.failure(.claude, reason: .payload, detail: "Window five_hour missing or unparseable resets_at timestamp"))
        sink.record(.failure(.claude, reason: .transport, detail: "HTTP 500: Internal Server Error"))
        sink.record(.failure(.claude, reason: .authFailure, detail: "Check Claude Code login keychain entry"))
        sink.record(.failure(.antigravity, reason: .unknown, detail: "Connection reset by peer"))

        let content = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(content.contains("[FAILURE] provider=claude reason=payload detail=\"Window five_hour missing or unparseable resets_at timestamp\""))
        XCTAssertTrue(content.contains("[FAILURE] provider=claude reason=transport detail=\"HTTP 500: Internal Server Error\""))
        XCTAssertTrue(content.contains("[FAILURE] provider=claude reason=authFailure detail=\"Check Claude Code login keychain entry\""))
        XCTAssertTrue(content.contains("[FAILURE] provider=antigravity reason=unknown detail=\"Connection reset by peer\""))
    }

    func testLogSinkRedactsSecretsFromFailureDetail() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)

        let sink = RuntimeLogSink(logFileURL: logURL, clock: clock)
        sink.record(.failure(.claude, reason: .transport, detail: "Failed with Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.e30.t-ID5_revealed"))
        sink.record(.failure(.claude, reason: .payload, detail: "Key sk-ant-api03-abcdef123456-secret failed"))
        sink.record(.failure(.claude, reason: .authFailure, detail: "Error at line 1\nwith token=super_secret_token_123\nand details"))

        let content = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertFalse(content.contains("eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"))
        XCTAssertFalse(content.contains("sk-ant-api03-abcdef123456-secret"))
        XCTAssertFalse(content.contains("super_secret_token_123"))
        XCTAssertTrue(content.contains("Bearer [REDACTED]"))
        XCTAssertTrue(content.contains("[REDACTED]"))
        XCTAssertTrue(content.contains("token=[REDACTED]"))
        // Multi-line detail must be flattened so agent.log maintains one line per record
        let lines = content.components(separatedBy: .newlines)
        for line in lines where line.contains("[FAILURE]") {
            XCTAssertTrue(line.contains("detail=\""))
            XCTAssertTrue(line.hasSuffix("\""))
        }
    }

    func testLogSinkStripsControlCharactersAndANSIEscapesFromWrittenLine() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)

        let sink = RuntimeLogSink(logFileURL: logURL, clock: clock)
        // ANSI CSI color sequence, NUL byte, DEL byte, and Right-to-Left Override (Cf format character)
        sink.record(.failure(.antigravity, reason: .transport, detail: "Error\u{001B}[31;1m red alert\u{001B}[0m\u{0000} with\u{007F} DEL and \u{202E}bidi text"))

        let content = try String(contentsOf: logURL, encoding: .utf8)
        let lines = content.components(separatedBy: .newlines).filter { $0.contains("[FAILURE]") }
        XCTAssertEqual(lines.count, 1)

        let line = lines[0]
        XCTAssertFalse(line.contains("\u{001B}"), "ANSI escape char must not survive in written line")
        XCTAssertFalse(line.contains("[31;1m"), "ANSI CSI sequence parameters must not survive in written line")
        XCTAssertFalse(line.contains("\u{0000}"), "NUL byte must not survive in written line")
        XCTAssertFalse(line.contains("\u{007F}"), "DEL character must not survive in written line")
        XCTAssertFalse(line.contains("\u{202E}"), "Unicode format character (bidi override) must not survive in written line")
        XCTAssertTrue(line.contains("detail=\"Error red alert with DEL and bidi text\""), "Got line: \(line)")
    }

    func testLogSinkRedactsBearerWithSlashAndSpecialCharactersInWrittenLine() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)

        let sink = RuntimeLogSink(logFileURL: logURL, clock: clock)
        sink.record(.failure(.claude, reason: .transport, detail: "Connection refused: Bearer abc/def+ghi== in session"))

        let content = try String(contentsOf: logURL, encoding: .utf8)
        let lines = content.components(separatedBy: .newlines).filter { $0.contains("[FAILURE]") }
        XCTAssertEqual(lines.count, 1)

        let line = lines[0]
        XCTAssertFalse(line.contains("abc"), "Token body must not survive")
        XCTAssertFalse(line.contains("/def"), "Token suffix after slash must not survive")
        XCTAssertFalse(line.contains("+ghi=="), "Base64 token characters must not survive")
        XCTAssertTrue(line.contains("detail=\"Connection refused: Bearer [REDACTED] in session\""), "Got line: \(line)")
    }

    func testLogSinkTruncatesOverLongDetailInWrittenLine() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)

        let sink = RuntimeLogSink(logFileURL: logURL, clock: clock)
        let overlong = String(repeating: "X", count: 800)
        sink.record(.failure(.antigravity, reason: .payload, detail: overlong))

        let content = try String(contentsOf: logURL, encoding: .utf8)
        let lines = content.components(separatedBy: .newlines).filter { $0.contains("[FAILURE]") }
        XCTAssertEqual(lines.count, 1)

        let line = lines[0]
        XCTAssertFalse(line.contains(String(repeating: "X", count: 498)), "Must not contain over 497 repeated characters")
        let expectedPrefix = String(repeating: "X", count: 497) + "… [truncated]"
        XCTAssertTrue(line.contains("detail=\"\(expectedPrefix)\""), "Written line must contain truncation marker. Got line: \(line)")
        XCTAssertEqual(expectedPrefix.utf8.count, RuntimeLogSink.maxDetailBytes)
    }

    func testLogSinkBoundsMultiByteUTF8ByteLengthAndPreservesValidUTF8() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)

        let sink = RuntimeLogSink(logFileURL: logURL, clock: clock)
        // 512 graphemes of multi-byte CJK character (3 bytes each = 1536 bytes)
        let multibyte = String(repeating: "中", count: 512)
        sink.record(.failure(.antigravity, reason: .payload, detail: multibyte))

        let data = try Data(contentsOf: logURL)
        guard let content = String(data: data, encoding: .utf8) else {
            XCTFail("Log file content must be valid UTF-8")
            return
        }

        let lines = content.components(separatedBy: .newlines).filter { $0.contains("[FAILURE]") }
        XCTAssertEqual(lines.count, 1)
        let line = lines[0]

        guard let detailStart = line.range(of: "detail=\"")?.upperBound,
              let detailEnd = line.range(of: "\"", options: .backwards)?.lowerBound,
              detailStart <= detailEnd else {
            XCTFail("Failed to extract detail field from: \(line)")
            return
        }
        let detailString = String(line[detailStart..<detailEnd])

        XCTAssertLessThanOrEqual(detailString.utf8.count, RuntimeLogSink.maxDetailBytes)
        XCTAssertTrue(detailString.hasSuffix("… [truncated]"))
        XCTAssertFalse(detailString.contains(String(repeating: "中", count: 512)))
    }

    func testLogSinkRedactsQuotedSecretsCompletely() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)

        let sink = RuntimeLogSink(logFileURL: logURL, clock: clock)
        sink.record(.failure(.claude, reason: .authFailure, detail: "Failed with token=\"abc def\" and secret='ghi jkl' in config"))

        let content = try String(contentsOf: logURL, encoding: .utf8)
        let lines = content.components(separatedBy: .newlines).filter { $0.contains("[FAILURE]") }
        XCTAssertEqual(lines.count, 1)
        let line = lines[0]

        XCTAssertFalse(line.contains("abc"), "Quoted token body must not survive")
        XCTAssertFalse(line.contains("def"), "Quoted token suffix after space must not survive")
        XCTAssertFalse(line.contains("ghi"), "Single-quoted secret body must not survive")
        XCTAssertFalse(line.contains("jkl"), "Single-quoted secret suffix after space must not survive")
        XCTAssertTrue(line.contains("detail=\"Failed with token=[REDACTED] and secret=[REDACTED] in config\""), "Got line: \(line)")
    }

    func testLogSinkRedactsDelimitedAndBracketedSecrets() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)

        let sink = RuntimeLogSink(logFileURL: logURL, clock: clock)
        sink.record(.failure(.claude, reason: .transport, detail: "Error at token=abc;def and token=abc,def with [token=secret_in_bracket] and (password=secret_in_paren) and token=secret_quote\""))

        let content = try String(contentsOf: logURL, encoding: .utf8)
        let lines = content.components(separatedBy: .newlines).filter { $0.contains("[FAILURE]") }
        XCTAssertEqual(lines.count, 1)
        let line = lines[0]

        XCTAssertFalse(line.contains("abc"), "Token body must not survive")
        XCTAssertFalse(line.contains(";def"), "Semicolon-delimited suffix must not survive")
        XCTAssertFalse(line.contains(",def"), "Comma-delimited suffix must not survive")
        XCTAssertFalse(line.contains("secret_in_bracket"), "Bracketed secret must not survive")
        XCTAssertFalse(line.contains("secret_in_paren"), "Parenthesized secret must not survive")
        XCTAssertFalse(line.contains("secret_quote"), "Quote-bounded secret must not survive")
        XCTAssertTrue(line.contains("detail=\"Error at token=[REDACTED] and token=[REDACTED] with [token=[REDACTED]] and (password=[REDACTED]) and token=[REDACTED]\\\"\""), "Got line: \(line)")
    }

    func testLogSinkTruncationImmediatelyAfterRedactionMarker() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)

        let sink = RuntimeLogSink(logFileURL: logURL, clock: clock)
        // maxPrefixBytes = 512 - 15 = 497.
        // "token=[REDACTED]" has 16 bytes.
        // Prefix length = 497 - 16 = 481 bytes.
        let prefix = String(repeating: "A", count: 481)
        let secret = "token=super_secret_payload_to_redact"
        let suffix = " " + String(repeating: "B", count: 200)
        sink.record(.failure(.antigravity, reason: .payload, detail: prefix + secret + suffix))

        let content = try String(contentsOf: logURL, encoding: .utf8)
        let lines = content.components(separatedBy: .newlines).filter { $0.contains("[FAILURE]") }
        XCTAssertEqual(lines.count, 1)
        let line = lines[0]

        XCTAssertFalse(line.contains("super_secret_payload_to_redact"), "Secret must be completely redacted")
        XCTAssertFalse(line.contains("B"), "Over-long suffix must be truncated")
        let expectedDetail = prefix + "token=[REDACTED]… [truncated]"
        XCTAssertTrue(line.contains("detail=\"\(expectedDetail)\""), "Must cleanly place truncation marker immediately after redaction marker without partial leaks. Got line: \(line)")
        XCTAssertEqual(expectedDetail.utf8.count, RuntimeLogSink.maxDetailBytes)
    }

    func testLogSinkEscapesBackslashesAndQuotesInWrittenLine() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)

        let sink = RuntimeLogSink(logFileURL: logURL, clock: clock)
        sink.record(.failure(.claude, reason: .payload, detail: #"Invalid path "C:\Users\Mark" at line 42"#))

        let content = try String(contentsOf: logURL, encoding: .utf8)
        let lines = content.components(separatedBy: .newlines).filter { $0.contains("[FAILURE]") }
        XCTAssertEqual(lines.count, 1)

        let line = lines[0]
        XCTAssertTrue(line.contains(#"detail="Invalid path \"C:\\Users\\Mark\" at line 42""#), "Got line: \(line)")
        XCTAssertTrue(line.hasSuffix("\""), "Written line must terminate with closing quote")
    }

    func testLogSinkWritesInfoMessageForPortDiagnostic() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)

        let sink = RuntimeLogSink(logFileURL: logURL, clock: clock)
        let summary = "[AGY-PORT-FAILURES] phase=warm attempts=[port=50001,kind=transport,url=-1004] omitted=0"
        sink.logInfo(summary)

        let content = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(content.contains("[INFO] [AGY-PORT-FAILURES] phase=warm attempts=[port=50001,kind=transport,url=-1004] omitted=0"))
    }

    func testLogSinkWritesAutomaticReadAdmissionAdmittedAndDeferredEvents() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestWallClock(fixedNow)

        let sink = RuntimeLogSink(logFileURL: logURL, clock: clock)
        sink.record(.automaticReadAdmission(.claude, intent: .scheduled, allowed: true))
        sink.record(.automaticReadAdmission(.antigravity, intent: .wake, allowed: false))
        sink.record(.automaticReadAdmission(.codex, intent: .scheduled, allowed: false))

        let content = try String(contentsOf: logURL, encoding: .utf8)
        let lines = content.components(separatedBy: .newlines).filter { $0.contains("[AUTO_READ]") }
        XCTAssertEqual(lines.count, 3)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso8601 = formatter.string(from: fixedNow)
        XCTAssertEqual(lines[0], "[\(iso8601)] [AUTO_READ] provider=claude intent=scheduled action=admitted")
        XCTAssertEqual(lines[1], "[\(iso8601)] [AUTO_READ] provider=antigravity intent=wake action=deferred")
        XCTAssertEqual(lines[2], "[\(iso8601)] [AUTO_READ] provider=codex intent=scheduled action=deferred")

        // Distinct from FAILURE lines
        XCTAssertFalse(content.contains("[FAILURE]"))
    }
}
