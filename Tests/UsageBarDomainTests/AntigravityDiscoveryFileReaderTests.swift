import Darwin
import Foundation
import os
import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class AntigravityDiscoveryFileReaderTests: XCTestCase {
    private var rootDir: URL!
    private var chmodRestoreDirs: [URL] = []

    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private var freshDate: Date { start.addingTimeInterval(1) }
    private var staleDate: Date { start.addingTimeInterval(-1) }
    private let fixtureToken = "0f3c2a1e-9b8d-4c7a-8e6f-5d4c3b2a1f0e"

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        rootDir = base.appendingPathComponent("discovery-reader-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for dir in chmodRestoreDirs {
            _ = chmod(dir.path, 0o755)
        }
        chmodRestoreDirs.removeAll()
        if let rootDir {
            try? FileManager.default.removeItem(at: rootDir)
        }
        try super.tearDownWithError()
    }

    // Not tested: `.wrongOwner` for a file. `expectedOwner` also governs the directory,
    // so a test cannot fail the file's owner check alone, and a file owned by another user needs root.

    private func makeDaemonDir(name: String = "daemon") throws -> URL {
        let dir = rootDir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(dir.path, 0o700), 0)
        return dir
    }

    private func goodJSON(pid: Int = 5011, httpsPort: Int? = 57234, token: String? = nil) -> Data {
        var obj: [String: Any] = [
            "pid": pid,
            "httpPort": 57235,
            "lsVersion": "2.37.0",
            "csrfToken": token ?? fixtureToken
        ]
        if let httpsPort {
            obj["httpsPort"] = httpsPort
        }
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    @discardableResult
    private func writeFile(
        in dir: URL,
        name: String,
        data: Data,
        mode: mode_t = 0o600,
        mtime: Date? = nil
    ) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: mtime ?? freshDate], ofItemAtPath: url.path)
        XCTAssertEqual(chmod(url.path, mode), 0)
        return url
    }

    func testFreshRecordForPIDIsFound() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_57235.json", data: goodJSON())

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        let lookup = try reader.lookup(pid: 5011, startedAt: start)

        guard case .found(let record) = lookup else {
            return XCTFail("Expected .found, got \(lookup)")
        }
        XCTAssertEqual(record.pid, 5011)
        XCTAssertEqual(record.httpsPort, 57234)
        XCTAssertEqual(record.csrfToken.reveal(), fixtureToken)
    }

    func testLsPrefixIsRead() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "ls_abc.json", data: goodJSON())

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        let lookup = try reader.lookup(pid: 5011, startedAt: start)

        guard case .found(let record) = lookup else {
            return XCTFail("Expected .found, got \(lookup)")
        }
        XCTAssertEqual(record.pid, 5011)
        XCTAssertEqual(record.httpsPort, 57234)
    }

    func testMissingDirectoryIsAbsent() throws {
        let missing = rootDir.appendingPathComponent("does-not-exist")
        let reader = AntigravityDiscoveryFileReader(directory: missing)
        let lookup = try reader.lookup(pid: 5011, startedAt: start)

        guard case .absent(let reason) = lookup else {
            return XCTFail("Expected .absent, got \(lookup)")
        }
        XCTAssertEqual(reason, .noDirectory)
    }

    func testOtherPIDIsAbsent() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_57127.json", data: goodJSON(pid: 4609))

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        let lookup = try reader.lookup(pid: 5011, startedAt: start)

        guard case .absent(let reason) = lookup else {
            return XCTFail("Expected .absent, got \(lookup)")
        }
        XCTAssertEqual(reason, .noRecordForProcess)
    }

    func testUnrelatedNamesIgnored() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "notes.json", data: Data("{".utf8))
        try writeFile(in: dir, name: "hub_1.txt", data: Data("{".utf8))
        try writeFile(in: dir, name: "xhub_1.json", data: Data("{".utf8))

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        let lookup = try reader.lookup(pid: 5011, startedAt: start)

        guard case .absent(let reason) = lookup else {
            return XCTFail("Expected .absent, got \(lookup)")
        }
        XCTAssertEqual(reason, .noRecordForProcess)
    }

    func testStaleRecordIsIgnored() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_57235.json", data: goodJSON(), mtime: staleDate)

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        let lookup = try reader.lookup(pid: 5011, startedAt: start)

        guard case .absent(let reason) = lookup else {
            return XCTFail("Expected .absent, got \(lookup)")
        }
        XCTAssertEqual(reason, .onlyStaleRecords)
    }

    func testMtimeEqualToStartIsFresh() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_57235.json", data: goodJSON(), mtime: start)

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        let lookup = try reader.lookup(pid: 5011, startedAt: start)

        guard case .found(let record) = lookup else {
            return XCTFail("Expected .found, got \(lookup)")
        }
        XCTAssertEqual(record.httpsPort, 57234)
    }

    func testTwoFreshRecordsForOnePIDThrowsDuplicate() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_1.json", data: goodJSON(pid: 5011, httpsPort: 57234))
        try writeFile(in: dir, name: "ls_x.json", data: goodJSON(pid: 5011, httpsPort: 57236))

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .duplicateRecord)
        }
    }

    func testValidAndInvalidRecordForOnePIDThrowsDuplicate() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_1.json", data: goodJSON(pid: 5011, httpsPort: 57234))
        try writeFile(in: dir, name: "ls_x.json", data: goodJSON(pid: 5011, httpsPort: nil))

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .duplicateRecord)
        }
    }

    func testMalformedNeighbourDoesNotBlockGoodRecord() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_1.json", data: goodJSON())
        try writeFile(in: dir, name: "hub_2.json", data: Data("{".utf8))

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        let lookup = try reader.lookup(pid: 5011, startedAt: start)

        guard case .found(let record) = lookup else {
            return XCTFail("Expected .found, got \(lookup)")
        }
        XCTAssertEqual(record.httpsPort, 57234)
    }

    func testOtherPIDWithBadPortAloneIsAbsent() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_1.json", data: goodJSON(pid: 4609, httpsPort: nil))

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        let lookup = try reader.lookup(pid: 5011, startedAt: start)

        guard case .absent(let reason) = lookup else {
            return XCTFail("Expected .absent, got \(lookup)")
        }
        XCTAssertEqual(reason, .noRecordForProcess)
    }

    func testMalformedOnlyThrowsRejected() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_2.json", data: Data("{".utf8))

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .rejectedFile(.malformed))
        }
    }

    func testFirstUnattributedRejectionByNameIsReported() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_a.json", data: Data("{".utf8))
        try writeFile(in: dir, name: "hub_b.json", data: goodJSON(), mode: 0o620)

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .rejectedFile(.malformed))
        }
    }

    func testRecordWithoutHTTPSPortThrowsNoHTTPSPort() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_1.json", data: goodJSON(pid: 5011, httpsPort: nil))

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .rejectedFile(.noHTTPSPort))
        }
    }

    func testBadFieldsRejected() throws {
        let badPayloads: [(String, String)] = [
            ("pid_zero", #"{"pid":0,"httpsPort":57234,"csrfToken":"\#(fixtureToken)"}"#),
            ("pid_string", #"{"pid":"5011","httpsPort":57234,"csrfToken":"\#(fixtureToken)"}"#),
            ("pid_bool", #"{"pid":true,"httpsPort":57234,"csrfToken":"\#(fixtureToken)"}"#),
            ("pid_fraction", #"{"pid":5011.5,"httpsPort":57234,"csrfToken":"\#(fixtureToken)"}"#),
            ("pid_overflow", #"{"pid":4294967296,"httpsPort":57234,"csrfToken":"\#(fixtureToken)"}"#),
            ("port_zero", #"{"pid":5011,"httpsPort":0,"csrfToken":"\#(fixtureToken)"}"#),
            ("port_high", #"{"pid":5011,"httpsPort":70000,"csrfToken":"\#(fixtureToken)"}"#),
            ("port_string", #"{"pid":5011,"httpsPort":"57234","csrfToken":"\#(fixtureToken)"}"#),
            ("port_bool", #"{"pid":5011,"httpsPort":true,"csrfToken":"\#(fixtureToken)"}"#),
            ("port_fraction", #"{"pid":5011,"httpsPort":57234.5,"csrfToken":"\#(fixtureToken)"}"#),
            ("token_31", #"{"pid":5011,"httpsPort":57234,"csrfToken":"\#(String(repeating: "a", count: 31))"}"#),
            ("token_129", #"{"pid":5011,"httpsPort":57234,"csrfToken":"\#(String(repeating: "a", count: 129))"}"#),
            ("token_g", #"{"pid":5011,"httpsPort":57234,"csrfToken":"\#(String(repeating: "a", count: 31))g"}"#),
            ("token_null", #"{"pid":5011,"httpsPort":57234,"csrfToken":null}"#),
            ("token_missing", #"{"pid":5011,"httpsPort":57234}"#),
            ("top_array", #"[{"pid":5011,"httpsPort":57234,"csrfToken":"\#(fixtureToken)"}]"#)
        ]

        for (label, json) in badPayloads {
            let dir = try makeDaemonDir(name: "bad-\(label)")
            try writeFile(in: dir, name: "hub_1.json", data: Data(json.utf8))
            let reader = AntigravityDiscoveryFileReader(directory: dir)
            XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start), "Case \(label) must throw") { error in
                XCTAssertEqual(
                    error as? AntigravityDiscoveryFileError,
                    .rejectedFile(.malformed),
                    "Case \(label) threw \(error)"
                )
            }
        }
    }

    func testTokenBoundaryLengthsAccepted() throws {
        for length in [32, 128] {
            let token = String(repeating: "a", count: length)
            let dir = try makeDaemonDir(name: "len-\(length)")
            try writeFile(in: dir, name: "hub_1.json", data: goodJSON(token: token))

            let reader = AntigravityDiscoveryFileReader(directory: dir)
            let lookup = try reader.lookup(pid: 5011, startedAt: start)
            guard case .found(let record) = lookup else {
                return XCTFail("Expected .found for length \(length), got \(lookup)")
            }
            XCTAssertEqual(record.csrfToken.reveal(), token)
        }
    }

    func testSymlinkedFileRejected() throws {
        let outside = rootDir.appendingPathComponent("outside.json")
        try goodJSON().write(to: outside)
        let dir = try makeDaemonDir()
        try FileManager.default.createSymbolicLink(
            at: dir.appendingPathComponent("hub_1.json"),
            withDestinationURL: outside
        )

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .rejectedFile(.symlink))
        }
    }

    func testDirectoryNamedLikeAFileRejected() throws {
        let dir = try makeDaemonDir()
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("hub_1.json"),
            withIntermediateDirectories: false
        )

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .rejectedFile(.notRegularFile))
        }
    }

    func testFIFORejectedWithoutBlocking() throws {
        let dir = try makeDaemonDir()
        let fifo = dir.appendingPathComponent("hub_1.json")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        let exp = expectation(description: "FIFO lookup finishes")
        let resultBox = OSAllocatedUnfairLock<Result<AntigravityDiscoveryLookup, Error>?>(initialState: nil)

        DispatchQueue.global().async {
            do {
                let res = try reader.lookup(pid: 5011, startedAt: self.start)
                resultBox.withLock { $0 = .success(res) }
            } catch {
                resultBox.withLock { $0 = .failure(error) }
            }
            exp.fulfill()
        }

        if XCTWaiter.wait(for: [exp], timeout: 2.0) == .timedOut {
            XCTFail("open blocked on a FIFO")
            var writeFd: Int32 = -1
            let deadline = Date().addingTimeInterval(5.0)
            while Date() < deadline {
                writeFd = open(fifo.path, O_WRONLY | O_NONBLOCK)
                if writeFd >= 0 || errno != ENXIO { break }
                usleep(50_000)
            }
            defer {
                if writeFd >= 0 { close(writeFd) }
            }
            _ = XCTWaiter.wait(for: [exp], timeout: 2.0)
            return
        }

        let captured = resultBox.withLock { $0 }
        guard case .failure(let error) = captured else {
            return XCTFail("Expected .rejectedFile(.notRegularFile), got \(String(describing: captured))")
        }
        XCTAssertEqual(error as? AntigravityDiscoveryFileError, .rejectedFile(.notRegularFile))
    }

    func testUnreadableFileRejected() throws {
        let dir = try makeDaemonDir()
        let file = try writeFile(in: dir, name: "hub_1.json", data: goodJSON(), mode: 0o000)
        defer { _ = chmod(file.path, 0o600) }

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .rejectedFile(.unreadable))
        }
    }

    func testGroupWritableFileRejected() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_1.json", data: goodJSON(), mode: 0o620)

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .rejectedFile(.writableByOthers))
        }
    }

    func testOversizeFileRejected() throws {
        let dir = try makeDaemonDir()
        var data = goodJSON()
        data.append(Data(repeating: 0x20, count: 4097 - data.count))
        XCTAssertEqual(data.count, 4097)
        try writeFile(in: dir, name: "hub_1.json", data: data)

        let checkedFiles = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reader = AntigravityDiscoveryFileReader(directory: dir, expectedOwner: geteuid()) { stage in
            if case .fileChecked(let name) = stage {
                checkedFiles.withLock { $0.append(name) }
            }
        }
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .rejectedFile(.tooLarge))
        }
        XCTAssertTrue(checkedFiles.withLock { $0.isEmpty }, "Oversize file must be rejected before the read")
    }

    func testFileRewrittenShorterAfterCheckRejected() throws {
        let dir = try makeDaemonDir()
        var initialData = goodJSON()
        initialData.append(Data(repeating: 0x20, count: 200))
        let file = try writeFile(in: dir, name: "hub_1.json", data: initialData)
        let shorterData = goodJSON(httpsPort: 57239)

        let reader = AntigravityDiscoveryFileReader(directory: dir, expectedOwner: geteuid()) { stage in
            if case .fileChecked("hub_1.json") = stage {
                let fd = open(file.path, O_WRONLY | O_TRUNC)
                if fd >= 0 {
                    _ = shorterData.withUnsafeBytes { raw in
                        Darwin.write(fd, raw.baseAddress!, raw.count)
                    }
                    close(fd)
                }
            }
        }

        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .rejectedFile(.changedDuringRead))
        }
    }

    func testFileRewrittenSameSizeAfterCheckRejected() throws {
        let dir = try makeDaemonDir()
        let initialData = goodJSON(httpsPort: 57234)
        let rewrittenData = goodJSON(httpsPort: 57239)
        XCTAssertEqual(initialData.count, rewrittenData.count)
        let file = try writeFile(in: dir, name: "hub_1.json", data: initialData)

        let reader = AntigravityDiscoveryFileReader(directory: dir, expectedOwner: geteuid()) { stage in
            if case .fileChecked("hub_1.json") = stage {
                let fd = open(file.path, O_WRONLY | O_TRUNC)
                if fd >= 0 {
                    _ = rewrittenData.withUnsafeBytes { raw in
                        Darwin.write(fd, raw.baseAddress!, raw.count)
                    }
                    close(fd)
                }
                try? FileManager.default.setAttributes(
                    [.modificationDate: self.freshDate.addingTimeInterval(10)],
                    ofItemAtPath: file.path
                )
            }
        }

        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .rejectedFile(.changedDuringRead))
        }
    }

    func testCancellationBetweenFilesStops() async throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_1.json", data: goodJSON(pid: 4609))
        try writeFile(in: dir, name: "hub_2.json", data: goodJSON(pid: 4610))

        let taskBox = OSAllocatedUnfairLock<Task<AntigravityDiscoveryLookup, Error>?>(initialState: nil)
        let checkedCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let reader = AntigravityDiscoveryFileReader(directory: dir, expectedOwner: geteuid()) { stage in
            if case .fileChecked = stage {
                checkedCount.withLock { $0 += 1 }
                let task = taskBox.withLock { $0 }
                task?.cancel()
            }
        }

        let task = Task<AntigravityDiscoveryLookup, Error> {
            while taskBox.withLock({ $0 == nil }) {
                await Task.yield()
            }
            return try reader.lookup(pid: 5011, startedAt: start)
        }
        taskBox.withLock { $0 = task }

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(checkedCount.withLock { $0 }, 1)
    }

    func testFileGrownAfterCheckRejected() throws {
        let dir = try makeDaemonDir()
        let file = try writeFile(in: dir, name: "hub_1.json", data: goodJSON())

        let reader = AntigravityDiscoveryFileReader(directory: dir, expectedOwner: geteuid()) { stage in
            if case .fileChecked("hub_1.json") = stage {
                let fd = open(file.path, O_WRONLY | O_APPEND)
                if fd >= 0 {
                    let padding = Data(repeating: 0x20, count: 5000)
                    _ = padding.withUnsafeBytes { raw in
                        Darwin.write(fd, raw.baseAddress!, raw.count)
                    }
                    close(fd)
                }
            }
        }

        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .rejectedFile(.tooLarge))
        }
    }

    func testDirectoryWrongOwnerThrows() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_1.json", data: goodJSON())

        let reader = AntigravityDiscoveryFileReader(directory: dir, expectedOwner: geteuid() + 1)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .untrustedDirectory)
        }
    }

    func testSymlinkedDirectoryThrows() throws {
        let realDir = try makeDaemonDir(name: "real-daemon")
        try writeFile(in: realDir, name: "hub_1.json", data: goodJSON())
        let linkDir = rootDir.appendingPathComponent("link-daemon")
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

        let reader = AntigravityDiscoveryFileReader(directory: linkDir)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .untrustedDirectory)
        }
    }

    func testPlainFileAsDirectoryThrows() throws {
        let fileDir = rootDir.appendingPathComponent("plain-file")
        try goodJSON().write(to: fileDir)

        let reader = AntigravityDiscoveryFileReader(directory: fileDir)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .untrustedDirectory)
        }
    }

    func testGroupWritableDirectoryThrows() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_1.json", data: goodJSON())
        XCTAssertEqual(chmod(dir.path, 0o720), 0)

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .untrustedDirectory)
        }
    }

    func testDirectoryUnderUnsearchableParentThrows() throws {
        let parent = rootDir.appendingPathComponent("locked-parent")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let dir = parent.appendingPathComponent("daemon")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(dir.path, 0o700), 0)
        try writeFile(in: dir, name: "hub_1.json", data: goodJSON())
        chmodRestoreDirs.append(parent)
        XCTAssertEqual(chmod(parent.path, 0o000), 0)

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .directoryUnreadable(EACCES))
        }
    }

    func testReplacedDirectoryAfterOpenIsNotRead() throws {
        let origDir = try makeDaemonDir(name: "orig")
        let otherDir = try makeDaemonDir(name: "other")
        let movedDir = rootDir.appendingPathComponent("orig_moved")

        try writeFile(in: origDir, name: "hub_1.json", data: goodJSON(pid: 5011, httpsPort: 57234))
        try writeFile(in: otherDir, name: "hub_1.json", data: goodJSON(pid: 5011, httpsPort: 59999))

        let reader = AntigravityDiscoveryFileReader(directory: origDir, expectedOwner: geteuid()) { stage in
            if case .directoryOpened = stage {
                _ = rename(origDir.path, movedDir.path)
                _ = symlink(otherDir.path, origDir.path)
            }
        }

        let lookup = try reader.lookup(pid: 5011, startedAt: start)
        guard case .found(let record) = lookup else {
            return XCTFail("Expected .found, got \(lookup)")
        }
        XCTAssertEqual(record.httpsPort, 57234)
    }

    func testSixtyFiveMatchingFilesThrows() throws {
        let dir = try makeDaemonDir()
        for i in 1...65 {
            try writeFile(in: dir, name: "hub_\(i).json", data: goodJSON(pid: 4609))
        }

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .tooManyFiles)
        }
    }

    func testSixtyFourMatchingFilesIsAllowed() throws {
        let dir = try makeDaemonDir()
        for i in 1...63 {
            try writeFile(in: dir, name: "hub_\(i).json", data: goodJSON(pid: 4609))
        }
        try writeFile(in: dir, name: "hub_64.json", data: goodJSON(pid: 5011, httpsPort: 57234))

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        let lookup = try reader.lookup(pid: 5011, startedAt: start)
        guard case .found(let record) = lookup else {
            return XCTFail("Expected .found, got \(lookup)")
        }
        XCTAssertEqual(record.httpsPort, 57234)
    }

    func testTwoHundredFiftySevenEntriesThrows() throws {
        let dir = try makeDaemonDir()
        try writeFile(in: dir, name: "hub_1.json", data: goodJSON(pid: 5011))
        for i in 1...256 {
            try writeFile(in: dir, name: "other_\(i)", data: Data())
        }

        let reader = AntigravityDiscoveryFileReader(directory: dir)
        XCTAssertThrowsError(try reader.lookup(pid: 5011, startedAt: start)) { error in
            XCTAssertEqual(error as? AntigravityDiscoveryFileError, .tooManyFiles)
        }
    }

    func testTokenNeverInErrorDescription() throws {
        func assertThrowsWithoutToken(
            _ label: String,
            expected expectedError: AntigravityDiscoveryFileError,
            _ block: () throws -> AntigravityDiscoveryLookup
        ) {
            do {
                _ = try block()
                XCTFail("Expected throw for \(label)")
            } catch {
                XCTAssertEqual(error as? AntigravityDiscoveryFileError, expectedError, "\(label) threw unexpected error: \(error)")
                XCTAssertFalse(String(describing: error).contains(fixtureToken), "\(label) leaked token in describing")
                XCTAssertFalse(String(reflecting: error).contains(fixtureToken), "\(label) leaked token in reflecting")
            }
        }

        // duplicateRecord
        let dupDir = try makeDaemonDir(name: "tok-dup")
        try writeFile(in: dupDir, name: "hub_1.json", data: goodJSON())
        try writeFile(in: dupDir, name: "ls_1.json", data: goodJSON())
        assertThrowsWithoutToken("duplicateRecord", expected: .duplicateRecord) {
            try AntigravityDiscoveryFileReader(directory: dupDir).lookup(pid: 5011, startedAt: start)
        }

        // noHTTPSPort
        let noPortDir = try makeDaemonDir(name: "tok-noport")
        try writeFile(in: noPortDir, name: "hub_1.json", data: goodJSON(httpsPort: nil))
        assertThrowsWithoutToken("noHTTPSPort", expected: .rejectedFile(.noHTTPSPort)) {
            try AntigravityDiscoveryFileReader(directory: noPortDir).lookup(pid: 5011, startedAt: start)
        }

        // malformed
        let malDir = try makeDaemonDir(name: "tok-mal")
        try writeFile(in: malDir, name: "hub_1.json", data: Data(#"{"csrfToken":"\#(fixtureToken)"}"#.utf8))
        assertThrowsWithoutToken("malformed", expected: .rejectedFile(.malformed)) {
            try AntigravityDiscoveryFileReader(directory: malDir).lookup(pid: 5011, startedAt: start)
        }

        // symlink
        let outside = rootDir.appendingPathComponent("tok-outside.json")
        try goodJSON().write(to: outside)
        let symDir = try makeDaemonDir(name: "tok-sym")
        try FileManager.default.createSymbolicLink(at: symDir.appendingPathComponent("hub_1.json"), withDestinationURL: outside)
        assertThrowsWithoutToken("symlink", expected: .rejectedFile(.symlink)) {
            try AntigravityDiscoveryFileReader(directory: symDir).lookup(pid: 5011, startedAt: start)
        }

        // notRegularFile
        let nrfDir = try makeDaemonDir(name: "tok-nrf")
        try FileManager.default.createDirectory(at: nrfDir.appendingPathComponent("hub_1.json"), withIntermediateDirectories: false)
        try writeFile(in: nrfDir, name: "hub_2.json", data: goodJSON(pid: 4609))
        assertThrowsWithoutToken("notRegularFile", expected: .rejectedFile(.notRegularFile)) {
            try AntigravityDiscoveryFileReader(directory: nrfDir).lookup(pid: 5011, startedAt: start)
        }

        // unreadable
        let unDir = try makeDaemonDir(name: "tok-unreadable")
        let unFile = try writeFile(in: unDir, name: "hub_1.json", data: goodJSON(), mode: 0o000)
        defer { _ = chmod(unFile.path, 0o600) }
        assertThrowsWithoutToken("unreadable", expected: .rejectedFile(.unreadable)) {
            try AntigravityDiscoveryFileReader(directory: unDir).lookup(pid: 5011, startedAt: start)
        }

        // writableByOthers
        let wboDir = try makeDaemonDir(name: "tok-wbo")
        try writeFile(in: wboDir, name: "hub_1.json", data: goodJSON(), mode: 0o620)
        assertThrowsWithoutToken("writableByOthers", expected: .rejectedFile(.writableByOthers)) {
            try AntigravityDiscoveryFileReader(directory: wboDir).lookup(pid: 5011, startedAt: start)
        }

        // tooLarge
        let bigDir = try makeDaemonDir(name: "tok-big")
        var big = goodJSON()
        big.append(Data(repeating: 0x20, count: 4097 - big.count))
        try writeFile(in: bigDir, name: "hub_1.json", data: big)
        assertThrowsWithoutToken("tooLarge", expected: .rejectedFile(.tooLarge)) {
            try AntigravityDiscoveryFileReader(directory: bigDir).lookup(pid: 5011, startedAt: start)
        }

        // changedDuringRead
        let chgDir = try makeDaemonDir(name: "tok-chg")
        var chgInit = goodJSON()
        chgInit.append(Data(repeating: 0x20, count: 100))
        let chgFile = try writeFile(in: chgDir, name: "hub_1.json", data: chgInit)
        let chgShort = goodJSON()
        let chgReader = AntigravityDiscoveryFileReader(directory: chgDir, expectedOwner: geteuid()) { stage in
            if case .fileChecked("hub_1.json") = stage {
                let fd = open(chgFile.path, O_WRONLY | O_TRUNC)
                if fd >= 0 {
                    _ = chgShort.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
                    close(fd)
                }
            }
        }
        assertThrowsWithoutToken("changedDuringRead", expected: .rejectedFile(.changedDuringRead)) {
            try chgReader.lookup(pid: 5011, startedAt: start)
        }

        // tooManyFiles
        let manyDir = try makeDaemonDir(name: "tok-many")
        for i in 1...65 {
            try writeFile(in: manyDir, name: "hub_\(i).json", data: goodJSON())
        }
        assertThrowsWithoutToken("tooManyFiles", expected: .tooManyFiles) {
            try AntigravityDiscoveryFileReader(directory: manyDir).lookup(pid: 5011, startedAt: start)
        }

        // untrustedDirectory
        let ownerDir = try makeDaemonDir(name: "tok-owner")
        try writeFile(in: ownerDir, name: "hub_1.json", data: goodJSON())
        assertThrowsWithoutToken("untrustedDirectory", expected: .untrustedDirectory) {
            try AntigravityDiscoveryFileReader(directory: ownerDir, expectedOwner: geteuid() + 1).lookup(pid: 5011, startedAt: start)
        }

        // directoryUnreadable
        let lockParent = rootDir.appendingPathComponent("tok-lock-parent")
        try FileManager.default.createDirectory(at: lockParent, withIntermediateDirectories: true)
        let lockDaemon = lockParent.appendingPathComponent("daemon")
        try FileManager.default.createDirectory(at: lockDaemon, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(lockDaemon.path, 0o700), 0)
        try writeFile(in: lockDaemon, name: "hub_1.json", data: goodJSON())
        chmodRestoreDirs.append(lockParent)
        XCTAssertEqual(chmod(lockParent.path, 0o000), 0)
        assertThrowsWithoutToken("directoryUnreadable", expected: .directoryUnreadable(EACCES)) {
            try AntigravityDiscoveryFileReader(directory: lockDaemon).lookup(pid: 5011, startedAt: start)
        }
    }
}
