import XCTest
@testable import UsageBarCore

/// Permissions and redaction. Deliberately exercises the real `FileLogSink` and
/// `SecureStore` against temporary paths rather than going through the global `Log`,
/// so these cannot interfere with — or be masked by — other suites' logger state.
final class SecureStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("usage-bar-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func mode(of url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))
            .flatMap { $0[.posixPermissions] as? NSNumber }?.intValue
    }

    // MARK: - Permissions

    func testLogSinkCreatesAnOwnerOnlyFileInAnOwnerOnlyDirectory() {
        let log = directory.appendingPathComponent("agent.log")
        FileLogSink(fileURL: log).write("hello")

        XCTAssertEqual(mode(of: log), 0o600)
        XCTAssertEqual(mode(of: directory), 0o700)
    }

    /// The case that matters on this machine: the files already existed at 0644.
    /// Creating with tight attributes does nothing for a file that is already there.
    func testWritingTightensAnExistingWorldReadableFile() throws {
        SecureStore.prepareDirectory(directory)
        let log = directory.appendingPathComponent("agent.log")
        FileManager.default.createFile(atPath: log.path, contents: Data("old\n".utf8),
                                       attributes: [.posixPermissions: 0o644])
        XCTAssertEqual(mode(of: log), 0o644)

        FileLogSink(fileURL: log).write("new line")

        XCTAssertEqual(mode(of: log), 0o600, "an existing loose file must be tightened, not left alone")
    }

    func testPrepareDirectoryTightensAnExistingLooseDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        XCTAssertEqual(mode(of: directory), 0o755)

        SecureStore.prepareDirectory(directory)

        XCTAssertEqual(mode(of: directory), 0o700)
    }

    /// `.atomic` writes a temp file and renames it over the target, so the mode set
    /// on the previous inode does not carry over. Hardening must follow every write.
    func testAtomicReplacementIsReHardened() throws {
        let file = directory.appendingPathComponent("state.json")
        try SecureStore.write(Data("one".utf8), to: file)
        XCTAssertEqual(mode(of: file), 0o600)

        try SecureStore.write(Data("two".utf8), to: file)

        XCTAssertEqual(mode(of: file), 0o600, "the replacement inode must be hardened too")
        XCTAssertEqual(try String(contentsOf: file), "two")
    }

    func testSafetyStateFileIsOwnerOnly() {
        let file = directory.appendingPathComponent("refresh-safety.json")
        let store = FileSafetyStateStore(url: file)
        store.save(RefreshSafetyState(consecutiveFailures: 2))

        XCTAssertEqual(mode(of: file), 0o600)
        XCTAssertNil(store.lastPersistError)
    }

    // MARK: - Redaction

    func testAnthropicPrefixedTokensAreScrubbedRegardlessOfLength() {
        let scrubbed = Redaction.scrub("authorization failed for sk-ant-oat01-abc123")
        XCTAssertFalse(scrubbed.contains("sk-ant-oat01-abc123"))
        XCTAssertTrue(scrubbed.contains("redacted"))
    }

    func testLongOpaqueRunsAreScrubbed() {
        let token = String(repeating: "a1B2", count: 30)   // 120 chars, mixed
        let scrubbed = Redaction.scrub("Bearer \(token) rejected")
        XCTAssertFalse(scrubbed.contains(token))
        XCTAssertTrue(scrubbed.contains("rejected"), "surrounding context must survive")
    }

    /// Scrubbing that mangles ordinary lines makes the log useless, which defeats the
    /// point of having one.
    func testOrdinaryDiagnosticsSurviveIntact() {
        let lines = [
            "refresh: ok — rotated=true validFor=28799s",
            "fetch: rate limited, backing off 196s",
            "refresh: BLOCKED — circuit open until 2026-08-09 04:30:00 +0000",
            "safety: could not persist state — permission denied (in-process protection still active)",
            "fetch: rejected credential and nothing newer in storage — refusing to renew",
        ]
        for line in lines {
            XCTAssertEqual(Redaction.scrub(line), line, "scrubber altered an ordinary line: \(line)")
        }
    }

    func testRequestIdsSurviveSoTheLogStaysUseful() {
        let line = "refresh: HTTP 400 — request_id req_011CdpKT5tNAHqgWfvdP3nfX"
        XCTAssertEqual(Redaction.scrub(line), line)
    }

    /// Stated as a reduction in risk, not a guarantee — a novel credential shape with
    /// no prefix and a short length would pass through, and the primary control
    /// remains not handing secrets to the logger.
    func testScrubbingIsBestEffortNotAGuarantee() {
        let shortSecret = "hunter2"
        XCTAssertEqual(Redaction.scrub(shortSecret), shortSecret,
                       "documented limitation: short unprefixed secrets are not detectable by shape")
    }
}
