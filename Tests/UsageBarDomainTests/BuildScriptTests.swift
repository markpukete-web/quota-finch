import XCTest

/// Sources build.sh without running it (the file runs `main` only when executed) and checks the decisions that keep a
/// build signed, hardened and free of personal strings: where the signing identity comes from, which codesign flags
/// it uses, what counts as a build number, and what the leak check rejects.
///
/// Every swift, codesign, xcrun, security and strip on PATH is a stand-in that exits 97. If build.sh ever ran `main`
/// on sourcing, the first `swift build` would fail here instead of building and signing (Neon, plan review F5).
/// SIGN_IDENTITY_FILE points into the temporary folder, so a real `.sign-identity.local` in the checkout never changes
/// a result (Hydrogen, plan review F4).
final class BuildScriptTests: XCTestCase {
    private var home: URL!

    private static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // Tests/UsageBarDomainTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // Repository Root

    private var buildScript: URL { Self.repositoryRoot.appendingPathComponent("build.sh") }
    private var blocked: URL { home.appendingPathComponent("blocked", isDirectory: true) }
    private var identityFile: URL { home.appendingPathComponent("identity") }

    override func setUpWithError() throws {
        try super.setUpWithError()
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("quota-finch-build-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        for name in ["swift", "codesign", "xcrun", "security", "strip"] {
            let stub = blocked.appendingPathComponent(name)
            try Data("#!/bin/sh\necho \"BLOCKED \(name)\" >&2\nexit 97\n".utf8).write(to: stub)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        }
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: home)
        home = nil
        super.tearDown()
    }

    private struct Outcome {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    /// Runs `body` in bash after sourcing build.sh. stdout and stderr go to separate files, so a test can tell an
    /// identity printed on stdout from a message printed on stderr (Neon, plan review F7).
    private func sourced(_ body: String, env: [String: String] = [:]) throws -> Outcome {
        let out = home.appendingPathComponent("stdout-\(UUID().uuidString)")
        let err = home.appendingPathComponent("stderr-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: out.path, contents: nil)
        FileManager.default.createFile(atPath: err.path, contents: nil)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "source \"$1\"\n" + body, "bash", buildScript.path]
        process.environment = [
            "HOME": home.path,
            "PATH": "\(blocked.path):/usr/bin:/bin:/usr/sbin:/sbin",
            "SIGN_IDENTITY_FILE": identityFile.path,
        ].merging(env) { _, new in new }
        process.standardOutput = try FileHandle(forWritingTo: out)
        process.standardError = try FileHandle(forWritingTo: err)
        try process.run()
        process.waitUntilExit()
        return Outcome(status: process.terminationStatus,
                       stdout: try String(contentsOf: out, encoding: .utf8),
                       stderr: try String(contentsOf: err, encoding: .utf8))
    }

    private func writeIdentityFile(_ text: String) throws {
        try Data(text.utf8).write(to: identityFile)
    }

    private func file(_ name: String, _ bytes: [UInt8]) throws -> String {
        let url = home.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url.path
    }

    private func bytes(_ parts: String...) -> [UInt8] {
        parts.flatMap { Array($0.utf8) + [0] }
    }

    private func scriptText() throws -> String {
        try String(contentsOf: buildScript, encoding: .utf8)
    }

    private func captures(_ pattern: String, in text: String) throws -> [String] {
        let regex = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    // MARK: - Sourcing

    /// SIGN_IDENTITY is set so that an unguarded `main` passes the identity check and stops at the `swift` stand-in
    /// with exit 97, rather than at the missing-identity message (Codex code review F9).
    func testSourcingRunsNothing() throws {
        let outcome = try sourced("echo sourced", env: ["SIGN_IDENTITY": "Test Id"])
        XCTAssertEqual(outcome.status, 0, outcome.stderr)
        XCTAssertEqual(outcome.stdout, "sourced\n")
        XCTAssertEqual(outcome.stderr, "")
    }

    // MARK: - Signing identity

    func testIdentityFromEnvironmentWins() throws {
        try writeIdentityFile("File Id\n")
        let outcome = try sourced("resolve_sign_identity", env: ["SIGN_IDENTITY": "Env Id"])
        XCTAssertEqual(outcome.status, 0, outcome.stderr)
        XCTAssertEqual(outcome.stdout, "Env Id\n")
    }

    func testIdentityFileIsTrimmedAndSkipsComments() throws {
        try writeIdentityFile("# note\n\n  File Id  \n")
        let outcome = try sourced("resolve_sign_identity")
        XCTAssertEqual(outcome.status, 0, outcome.stderr)
        XCTAssertEqual(outcome.stdout, "File Id\n")
    }

    func testIdentityFileWithoutFinalNewline() throws {
        try writeIdentityFile("File Id")
        let outcome = try sourced("resolve_sign_identity")
        XCTAssertEqual(outcome.status, 0, outcome.stderr)
        XCTAssertEqual(outcome.stdout, "File Id\n")
    }

    /// A file saved with Windows line endings: a line holding only a carriage return is blank, not an identity
    /// (Codex code review F5).
    func testIdentityFileWithCRLFLineEndings() throws {
        try writeIdentityFile("# note\r\n\r\nFile Id\r\n")
        let outcome = try sourced("resolve_sign_identity")
        XCTAssertEqual(outcome.status, 0, outcome.stderr)
        XCTAssertEqual(outcome.stdout, "File Id\n")
    }

    /// A file that exists but cannot be read stops with its own message, not the missing-identity instructions
    /// (Codex code review F6).
    func testUnreadableIdentityFileIsReported() throws {
        try writeIdentityFile("File Id\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: identityFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: identityFile.path) }
        let outcome = try sourced("resolve_sign_identity")
        XCTAssertEqual(outcome.status, 1)
        XCTAssertEqual(outcome.stdout, "")
        XCTAssertTrue(outcome.stderr.contains("cannot read"), outcome.stderr)
        XCTAssertFalse(outcome.stderr.contains("no signing identity"), outcome.stderr)
    }

    /// A failed trim of SIGN_IDENTITY stops with its own message, and never falls back to the file (Codex code
    /// re-review F6).
    func testFailedTrimOfEnvironmentIdentityStops() throws {
        try writeIdentityFile("File Id\n")
        let broken = home.appendingPathComponent("broken-sed", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        let stub = broken.appendingPathComponent("sed")
        try Data("#!/bin/sh\nexit 2\n".utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        let outcome = try sourced("resolve_sign_identity", env: [
            "SIGN_IDENTITY": "Env Id",
            "PATH": "\(broken.path):\(blocked.path):/usr/bin:/bin:/usr/sbin:/sbin",
        ])
        XCTAssertEqual(outcome.status, 1)
        XCTAssertEqual(outcome.stdout, "")
        XCTAssertTrue(outcome.stderr.contains("SIGN_IDENTITY"), outcome.stderr)
    }

    func testBlankEnvironmentFallsBackToFile() throws {
        try writeIdentityFile("File Id\n")
        let outcome = try sourced("resolve_sign_identity", env: ["SIGN_IDENTITY": "   "])
        XCTAssertEqual(outcome.status, 0, outcome.stderr)
        XCTAssertEqual(outcome.stdout, "File Id\n")
    }

    private func assertNoIdentity(_ outcome: Outcome, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(outcome.status, 1, file: file, line: line)
        XCTAssertEqual(outcome.stdout, "", file: file, line: line)
        XCTAssertTrue(outcome.stderr.contains("SIGN_IDENTITY"), outcome.stderr, file: file, line: line)
        XCTAssertTrue(outcome.stderr.contains(".sign-identity.local"), outcome.stderr, file: file, line: line)
        XCTAssertFalse(outcome.stderr.contains("ad hoc"), outcome.stderr, file: file, line: line)
    }

    func testNoIdentityStopsWithInstructions() throws {
        assertNoIdentity(try sourced("resolve_sign_identity"))
    }

    func testCommentOnlyFileStopsWithInstructions() throws {
        try writeIdentityFile("# only\n\n")
        assertNoIdentity(try sourced("resolve_sign_identity"))
    }

    private func assertAdHocRefused(_ outcome: Outcome, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(outcome.status, 1, file: file, line: line)
        XCTAssertEqual(outcome.stdout, "", file: file, line: line)
        XCTAssertTrue(outcome.stderr.contains("ad hoc"), outcome.stderr, file: file, line: line)
        XCTAssertFalse(outcome.stderr.contains(".sign-identity.local"), outcome.stderr, file: file, line: line)
    }

    func testAdHocIdentityIsRefused() throws {
        assertAdHocRefused(try sourced("resolve_sign_identity", env: ["SIGN_IDENTITY": "-"]))
    }

    func testPaddedAdHocIdentityIsRefused() throws {
        assertAdHocRefused(try sourced("resolve_sign_identity", env: ["SIGN_IDENTITY": " - "]))
    }

    func testAdHocIdentityFromFileIsRefused() throws {
        try writeIdentityFile("-\n")
        assertAdHocRefused(try sourced("resolve_sign_identity"))
    }

    // MARK: - Build number

    func testBuildNumberMustBeWholeNumber() throws {
        for good in ["1", "42"] {
            let outcome = try sourced("check_build_number '\(good)'")
            XCTAssertEqual(outcome.status, 0, "\(good): \(outcome.stderr)")
        }
        for bad in ["1.2", "", "abc", "1a", " 1"] {
            let outcome = try sourced("check_build_number '\(bad)'")
            XCTAssertEqual(outcome.status, 1, "\"\(bad)\" was accepted")
            XCTAssertTrue(outcome.stderr.contains("APP_BUILD"), outcome.stderr)
            XCTAssertTrue(outcome.stderr.contains("\"\(bad)\""), outcome.stderr)
        }
    }

    /// APP_VERSION goes into both plists as raw XML, so only dotted whole numbers pass (Codex code review F7).
    func testVersionMustBeDottedNumbers() throws {
        for good in ["1", "1.0", "0.9", "1.2.3"] {
            let outcome = try sourced("check_app_version '\(good)'")
            XCTAssertEqual(outcome.status, 0, "\(good): \(outcome.stderr)")
        }
        for bad in ["", "0.9&1", "1..2", "v1", "1.2.3.4", "1.0 "] {
            let outcome = try sourced("check_app_version '\(bad)'")
            XCTAssertEqual(outcome.status, 1, "\"\(bad)\" was accepted")
            XCTAssertTrue(outcome.stderr.contains("APP_VERSION"), outcome.stderr)
        }
    }

    // MARK: - Codesign flags

    func testCodesignFlagsTimestampOnlyOnRequest() throws {
        let offline = try sourced("codesign_flags")
        XCTAssertEqual(offline.status, 0, offline.stderr)
        XCTAssertEqual(offline.stdout, "--force\n--options\nruntime\n--timestamp=none\n")
        let release = try sourced("codesign_flags", env: ["SIGN_TIMESTAMP": "1"])
        XCTAssertEqual(release.status, 0, release.stderr)
        XCTAssertEqual(release.stdout, "--force\n--options\nruntime\n--timestamp\n")
    }

    /// The runtime check reads the hardened-runtime bit (0x10000) from the CodeDirectory flags, not the text
    /// "(runtime)" anywhere in the output, which a bundle path could hold (Codex code re-review F3).
    func testSignatureRuntimeBitIsReadFromCodeDirectoryFlags() throws {
        let hardened = "Executable=/x/App.app/Contents/MacOS/app\nCodeDirectory v=20500 size=8258 flags=0x10000(runtime) hashes=251+3 location=embedded\n"
        let combined = "CodeDirectory v=20500 size=8258 flags=0x12000(library-validation,runtime) hashes=1+3 location=embedded\n"
        let plain = "Executable=/x/(runtime)/App.app/Contents/MacOS/app\nCodeDirectory v=20500 size=8258 flags=0x0(none) hashes=1+3 location=embedded\n"
        let missing = "Executable=/x/App.app/Contents/MacOS/app\n"
        for (text, expected) in [(hardened, Int32(0)), (combined, 0), (plain, 1), (missing, 1)] {
            let outcome = try sourced("signature_has_runtime \"$SIGNATURE_TEXT\"", env: ["SIGNATURE_TEXT": text])
            XCTAssertEqual(outcome.status, expected, text)
        }
    }

    // MARK: - Leak check

    func testLeakCheckRejectsHomePath() throws {
        let path = try file("home-path", bytes("abc", "/Users/someone/x"))
        let outcome = try sourced("assert_no_leaks \"\(path)\"")
        XCTAssertEqual(outcome.status, 1)
        XCTAssertTrue(outcome.stderr.contains(path), outcome.stderr)
        XCTAssertTrue(outcome.stderr.contains("contains a home path"), outcome.stderr)
        XCTAssertFalse(outcome.stderr.contains("email address"), outcome.stderr)
    }

    func testLeakCheckRejectsEmailAddress() throws {
        let path = try file("email", bytes("x", "person@example.org"))
        let outcome = try sourced("assert_no_leaks \"\(path)\"")
        XCTAssertEqual(outcome.status, 1)
        XCTAssertTrue(outcome.stderr.contains(path), outcome.stderr)
        XCTAssertTrue(outcome.stderr.contains("contains an email address"), outcome.stderr)
        XCTAssertFalse(outcome.stderr.contains("home path"), outcome.stderr)
    }

    func testLeakCheckReportsEveryFile() throws {
        let first = try file("first", bytes("/Users/someone/a"))
        let second = try file("second", bytes("/Users/someone/b"))
        let outcome = try sourced("assert_no_leaks \"\(first)\" \"\(second)\"")
        XCTAssertEqual(outcome.status, 1)
        XCTAssertTrue(outcome.stderr.contains(first), outcome.stderr)
        XCTAssertTrue(outcome.stderr.contains(second), outcome.stderr)
    }

    /// Guards against a return to `strings - | grep -q`. The leak comes first and the filler is short NUL-separated
    /// strings, so `grep -q` matches and exits while `strings -` still has about 270 KB to write. Piped under
    /// `pipefail`, that check exits 141 and misses the leak (Hydrogen, plan review F1; Neon, plan re-review N1).
    func testLeakCheckFindsLeakInLargeFile() throws {
        var contents = bytes("/Users/someone/x")
        for _ in 0..<30_000 { contents += bytes("AAAAAAAA") }
        let path = try file("large", contents)
        let outcome = try sourced("assert_no_leaks \"\(path)\"")
        XCTAssertEqual(outcome.status, 1, outcome.stderr)
        // The exact message: the grep-error guard turns the old pipe's exit 141 into "cannot scan … for home paths",
        // which fails the build for the wrong reason (Lead gate, M9, 1 Dec 2026).
        XCTAssertTrue(outcome.stderr.contains("contains a home path"), outcome.stderr)
        XCTAssertFalse(outcome.stderr.contains("cannot scan"), outcome.stderr)
    }

    /// `strings -` cuts a printable run at about 1,000 bytes, so a leak after a long run never reached its output.
    /// The check reads the raw bytes instead (Codex code review F1).
    func testLeakCheckFindsLeaksAfterLongPrintableRuns() throws {
        let filler = String(repeating: "1", count: 1_200)
        let home = try file("long-home", Array((filler + "/Users/alice/x").utf8) + [0])
        let homeOutcome = try sourced("assert_no_leaks \"\(home)\"")
        XCTAssertEqual(homeOutcome.status, 1, homeOutcome.stderr)
        XCTAssertTrue(homeOutcome.stderr.contains("contains a home path"), homeOutcome.stderr)
        let email = try file("long-email", Array((filler + " person@example.org").utf8) + [0])
        let emailOutcome = try sourced("assert_no_leaks \"\(email)\"")
        XCTAssertEqual(emailOutcome.status, 1, emailOutcome.stderr)
        XCTAssertTrue(emailOutcome.stderr.contains("contains an email address"), emailOutcome.stderr)
    }

    /// grep exits 2 on an error. That must stop the build, not read as "no match" (Codex code review F2).
    func testLeakCheckFailsWhenTheScanFails() throws {
        let broken = home.appendingPathComponent("broken", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        let stub = broken.appendingPathComponent("grep")
        try Data("#!/bin/sh\necho \"grep: read error\" >&2\nexit 2\n".utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        let clean = try file("clean", bytes("hello"))
        let outcome = try sourced("assert_no_leaks \"\(clean)\"",
                                  env: ["PATH": "\(broken.path):\(blocked.path):/usr/bin:/bin:/usr/sbin:/sbin"])
        XCTAssertEqual(outcome.status, 1)
        XCTAssertTrue(outcome.stderr.contains("cannot scan"), outcome.stderr)
        XCTAssertTrue(outcome.stderr.contains(clean), outcome.stderr)
    }

    func testLeakCheckPassesCleanFiles() throws {
        let first = try file("clean-a", bytes("hello", "/usr/lib/x"))
        let second = try file("clean-b", bytes("hello", "/usr/lib/x"))
        let outcome = try sourced("assert_no_leaks \"\(first)\" \"\(second)\"")
        XCTAssertEqual(outcome.status, 0, outcome.stderr)
        XCTAssertEqual(outcome.stderr, "")
    }

    func testLeakCheckFailsOnMissingFileOrNoFiles() throws {
        let missing = home.appendingPathComponent("missing").path
        let absent = try sourced("assert_no_leaks \"\(missing)\"")
        XCTAssertEqual(absent.status, 1)
        XCTAssertTrue(absent.stderr.contains("cannot read"), absent.stderr)
        let none = try sourced("assert_no_leaks")
        XCTAssertEqual(none.status, 1)
        XCTAssertTrue(none.stderr.contains("at least one file"), none.stderr)
    }

    // MARK: - Script text

    func testScriptHoldsNoIdentityOrEmail() throws {
        let text = try scriptText()
        XCTAssertFalse(text.contains("Apple Development:"))
        XCTAssertFalse(text.contains("Developer ID Application:"))
        let email = try NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)
        XCTAssertNil(email.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)))
    }

    func testBothSignaturesUseTheSharedFlags() throws {
        let signing = try scriptText().split(separator: "\n").filter { line in
            line.range(of: #"^\s*(if ! )?codesign .*--sign"#, options: .regularExpression) != nil
        }
        XCTAssertEqual(signing.count, 2, signing.joined(separator: "\n"))
        for line in signing {
            XCTAssertTrue(line.contains("\"${FLAGS[@]}\""), String(line))
        }
    }

    func testHelperAndAppCarryVersionKeys() throws {
        let text = try scriptText()
        XCTAssertEqual(try captures(#"<key>CFBundleShortVersionString</key><string>([^<]+)</string>"#, in: text),
                       ["$APP_VERSION", "$APP_VERSION"])
        XCTAssertEqual(try captures(#"<key>CFBundleVersion</key><string>([^<]+)</string>"#, in: text),
                       ["$APP_BUILD", "$APP_BUILD"])
        // A quoted heredoc would write the text "$APP_VERSION" into the plist instead of the version.
        XCTAssertEqual(try captures(#"cat > "[^"]+/Info\.plist" <<('?\w+'?)$"#, in: text), ["HELPER_PLIST", "PLIST"])
    }

    /// Plan 2026-12-12-about-window.md (Codex plan review P7): the copyright goes into the app's Info.plist once, and
    /// not into the helper's.
    func testCopyrightKeyIsInTheAppPlistOnly() throws {
        let script = try String(contentsOf: buildScript, encoding: .utf8)
        XCTAssertEqual(script.components(separatedBy: "NSHumanReadableCopyright").count - 1, 1)
        let app = try XCTUnwrap(script.range(of: #"cat > "$APP/Contents/Info.plist" <<PLIST"#))
        let appEnd = try XCTUnwrap(script.range(of: "\nPLIST\n", range: app.upperBound..<script.endIndex))
        XCTAssertTrue(
            script[app.upperBound..<appEnd.lowerBound]
                .contains("<key>NSHumanReadableCopyright</key><string>© 2026 Mark Ma</string>")
        )
    }

    /// Plan 2026-12-17-ats-loopback-exception.md: the app's plist lets plain http through ATS for 127.0.0.1 and for
    /// nothing else, and the helper's plist has no ATS key. Parsed, not matched as text, so a malformed plist fails.
    /// Compared as NSDictionary: a typed cast gives nil, not an inequality, when a sibling key is added.
    func testAppPlistExemptsOnlyLoopbackFromATS() throws {
        let script = try scriptText()
        XCTAssertEqual(script.components(separatedBy: "<key>NSAppTransportSecurity</key>").count - 1, 1,
                       "the ATS key must be written once, in the app's plist and not the helper's")
        let app = try XCTUnwrap(script.range(of: #"cat > "$APP/Contents/Info.plist" <<PLIST"#))
        let appEnd = try XCTUnwrap(script.range(of: "\nPLIST\n", range: app.upperBound..<script.endIndex))
        let xml = script[app.upperBound..<appEnd.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "$APP_VERSION", with: "1.0.0")
            .replacingOccurrences(of: "$APP_BUILD", with: "1")
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(xml.utf8), format: nil) as? NSDictionary
        )
        let ats = try XCTUnwrap(plist["NSAppTransportSecurity"] as? NSDictionary)
        XCTAssertEqual(
            ats,
            ["NSExceptionDomains": ["127.0.0.1": ["NSExceptionAllowsInsecureHTTPLoads": true]]] as NSDictionary
        )
    }

}
