import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class FileProviderStateStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("usagebar-state-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func mode(of url: URL) throws -> Int16 {
        let value = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
        return try XCTUnwrap(value as? NSNumber).int16Value
    }

    func testSavesAndReloadsInAFreshStore() throws {
        let store = try FileProviderStateStore(directory: directory)
        try store.save(ProviderPollingState(provider: .claude,
                                            notBefore: Date(timeIntervalSince1970: 1_786_000_196),
                                            consecutiveFailures: 2))

        // A SECOND, newly constructed store. Reading back from the same instance
        // would only prove it has a dictionary.
        let reopened = try FileProviderStateStore(directory: directory)
        let loaded = try XCTUnwrap(reopened.load(.claude))
        XCTAssertEqual(loaded.consecutiveFailures, 2)
        let notBefore = try XCTUnwrap(loaded.notBefore)
        XCTAssertEqual(notBefore.timeIntervalSince1970, 1_786_000_196, accuracy: 1e-3)
    }

    func testACorruptProviderFileDoesNotAffectOthers() throws {
        let store = try FileProviderStateStore(directory: directory)
        try store.save(ProviderPollingState(provider: .claude, consecutiveFailures: 1))
        try store.save(ProviderPollingState(provider: .codex, consecutiveFailures: 2))
        try store.save(ProviderPollingState(provider: .antigravity, consecutiveFailures: 3))
        try Data("{ not json".utf8).write(to: directory.appendingPathComponent("codex.json"))

        let reopened = try FileProviderStateStore(directory: directory)
        XCTAssertNil(reopened.load(.codex))
        XCTAssertEqual(reopened.load(.claude)?.consecutiveFailures, 1)
        XCTAssertEqual(reopened.load(.antigravity)?.consecutiveFailures, 3)
        XCTAssertEqual(reopened.loadAll().count, 2)
    }

    /// Decoding independently is not enough. Without binding the filename to the
    /// body, a valid claude.json whose body claims Codex would populate the Codex
    /// slot, and enumeration order would decide the winner when codex.json exists.
    func testAFileWhoseBodyClaimsAnotherProviderIsRejected() throws {
        let store = try FileProviderStateStore(directory: directory)
        try store.save(ProviderPollingState(provider: .antigravity, consecutiveFailures: 7))

        let impostor = ProviderPollingState(provider: .codex, consecutiveFailures: 99)
        try CacheCoding.encoder().encode(impostor).write(to: directory.appendingPathComponent("claude.json"))

        let reopened = try FileProviderStateStore(directory: directory)
        XCTAssertNil(reopened.load(.claude), "the file's body disagreed with its name")
        XCTAssertNil(reopened.load(.codex), "and it must NOT be reassigned to the provider it claims")
        XCTAssertEqual(reopened.load(.antigravity)?.consecutiveFailures, 7, "a valid record is unaffected")
    }

    func testFilesAre0600UnderA0700Directory() throws {
        let store = try FileProviderStateStore(directory: directory)
        try store.save(ProviderPollingState(provider: .claude))
        XCTAssertEqual(try mode(of: directory), 0o700)
        XCTAssertEqual(try mode(of: directory.appendingPathComponent("claude.json")), 0o600)
    }

    /// An atomic write replaces the inode, so permissions set before the write do
    /// not survive it. Hardening must happen after every write.
    func testAnExistingLooseFileIsTightenedOnWrite() throws {
        try SecureFileStore.prepareDirectory(directory)
        let target = directory.appendingPathComponent("claude.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)

        let store = try FileProviderStateStore(directory: directory)
        try store.save(ProviderPollingState(provider: .claude))
        XCTAssertEqual(try mode(of: target), 0o600)
    }

    /// An existing loose DIRECTORY is tightened too, against this helper rather
    /// than relying on a legacy test covering a different type.
    func testAnExistingLooseDirectoryIsTightened() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        try SecureFileStore.prepareDirectory(directory)
        XCTAssertEqual(try mode(of: directory), 0o700)
    }

    /// Sanitisation must happen on the real load path. A test calling the pure
    /// method directly would stay green if the store stopped calling it.
    func testHostileStateIsSanitizedByTheStoreOnLoad() throws {
        try SecureFileStore.prepareDirectory(directory)
        let now = Date(timeIntervalSince1970: 1_786_000_000)
        let hostile = ProviderPollingState(
            provider: .claude,
            nextAttemptAt: now.addingTimeInterval(400 * 86_400),
            notBefore: now.addingTimeInterval(400 * 86_400),
            lastAttempt: now.addingTimeInterval(400 * 86_400),
            consecutiveFailures: -5
        )
        try CacheCoding.encoder().encode(hostile).write(to: directory.appendingPathComponent("claude.json"))

        let store = try FileProviderStateStore(directory: directory, now: now)
        let loaded = try XCTUnwrap(store.load(.claude))
        XCTAssertNil(loaded.nextAttemptAt)
        XCTAssertNil(loaded.notBefore)
        XCTAssertEqual(loaded.lastAttempt, now)
        XCTAssertEqual(loaded.consecutiveFailures, 0)
    }

    func testEveryWrittenFileStaysInsideTheDirectory() throws {
        let store = try FileProviderStateStore(directory: directory)
        for provider in [ProviderID.claude, .codex, .antigravity] {
            try store.save(ProviderPollingState(provider: provider))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
                       ["antigravity.json", "claude.json", "codex.json"])
    }

    func testInitialisationThrowsWhenDirectoryIsARegularFile() throws {
        try Data("regular file".utf8).write(to: directory)
        XCTAssertThrowsError(try FileProviderStateStore(directory: directory))
    }

    func testPrepareDirectoryThrowsWhenPathIsARegularFile() throws {
        try Data("regular file".utf8).write(to: directory)
        XCTAssertThrowsError(try SecureFileStore.prepareDirectory(directory)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .ENOTDIR)
        }
    }
}
