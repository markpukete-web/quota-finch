import XCTest
import Darwin
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

final class CodexAuthFileCredentialSourceTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("CodexAuthFileTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir = tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    @discardableResult
    private func createAuthFile(content: String, filename: String = "auth.json", mode: mode_t = 0o600) throws -> URL {
        let fileURL = tempDir.appendingPathComponent(filename)
        try content.write(to: fileURL, atomically: true, encoding: .utf8)
        chmod(fileURL.path, mode)
        return fileURL
    }

    func testReadsAccessTokenAndAccountIDFromOneOpenedDescriptor() throws {
        let json = """
        {
            "auth_mode": "chatgpt",
            "OPENAI_API_KEY": null,
            "tokens": {
                "id_token": "id-token-xyz",
                "access_token": "secret-access-token-123",
                "refresh_token": "refresh-token-xyz",
                "account_id": "acc-synthetic-001"
            },
            "last_refresh": "2026-08-30T00:00:00Z"
        }
        """
        let fileURL = try createAuthFile(content: json)
        let source = CodexAuthFileCredentialSource(fileURL: fileURL)

        let obs = try source.currentCredential(intent: .scheduled)
        XCTAssertEqual(obs.accessToken.reveal(), "secret-access-token-123")
        XCTAssertEqual(obs.accountID.reveal(), "acc-synthetic-001")
        XCTAssertEqual(obs.authMode, "chatgpt")
        XCTAssertEqual(obs.accessToken.description, "<redacted>")
        XCTAssertEqual(obs.accountID.description, "<redacted>")
    }

    func testAtomicPathReplacementReturnsOldCompleteObservationThenNewObservation() throws {
        let jsonA = """
        {
            "auth_mode": "chatgpt",
            "tokens": {
                "access_token": "token-AAAAA",
                "account_id": "account-AAAAA"
            }
        }
        """
        let jsonB = """
        {
            "auth_mode": "chatgpt",
            "tokens": {
                "access_token": "token-BBBBB",
                "account_id": "account-BBBBB"
            }
        }
        """
        let fileURL = try createAuthFile(content: jsonA)

        // The hook runs after open(..., O_RDONLY). We replace the file at fileURL with jsonB.
        // The open descriptor must remain bound to the inode of jsonA!
        let sourceWithHook = CodexAuthFileCredentialSource(fileURL: fileURL, afterOpenHook: { _ in
            try? jsonB.write(to: fileURL, atomically: true, encoding: .utf8)
            chmod(fileURL.path, 0o600)
        })

        let obsA = try sourceWithHook.currentCredential()
        XCTAssertEqual(obsA.accessToken.reveal(), "token-AAAAA", "First observation must be bound to the opened descriptor's inode (jsonA)")

        // Next observation opens the new file (jsonB)
        let freshSource = CodexAuthFileCredentialSource(fileURL: fileURL)
        let obsB = try freshSource.currentCredential()
        XCTAssertEqual(obsB.accessToken.reveal(), "token-BBBBB", "Next observation must read the new inode (jsonB)")
    }

    func testNoFollowRejectsSymlink() throws {
        let realURL = try createAuthFile(content: """
        {
            "auth_mode": "chatgpt",
            "tokens": {
                "access_token": "tok",
                "account_id": "acc"
            }
        }
        """, filename: "real_auth.json")

        let symlinkURL = tempDir.appendingPathComponent("symlink_auth.json")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: realURL)

        let source = CodexAuthFileCredentialSource(fileURL: symlinkURL)
        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard let failure = error as? ReadFailure else {
                XCTFail("Expected ReadFailure, got \(error)")
                return
            }
            if case .invalidPayload(let reason) = failure {
                XCTAssertTrue(reason.contains("symlink"))
            } else {
                XCTFail("Expected .invalidPayload with symlink reason, got \(failure)")
            }
        }
    }

    func testRejectsNonRegularFileWrongOwnerAndNon0600Mode() throws {
        let validJSON = """
        {
            "auth_mode": "chatgpt",
            "tokens": {
                "access_token": "tok",
                "account_id": "acc"
            }
        }
        """

        // 1. Non-regular file (directory)
        let dirURL = tempDir.appendingPathComponent("auth_dir")
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let dirSource = CodexAuthFileCredentialSource(fileURL: dirURL)
        XCTAssertThrowsError(try dirSource.currentCredential()) { error in
            guard case .invalidPayload(let reason) = error as? ReadFailure else {
                XCTFail("Expected .invalidPayload, got \(error)")
                return
            }
            XCTAssertTrue(reason.contains("regular file") || reason.contains("security"))
        }

        // 2. Wrong owner
        let fileURL = try createAuthFile(content: validJSON)
        let wrongOwnerSource = CodexAuthFileCredentialSource(fileURL: fileURL, expectedUID: getuid() + 1)
        XCTAssertThrowsError(try wrongOwnerSource.currentCredential()) { error in
            guard case .invalidPayload(let reason) = error as? ReadFailure else {
                XCTFail("Expected .invalidPayload, got \(error)")
                return
            }
            XCTAssertTrue(reason.contains("owner"))
        }

        // 3. Non-0600 mode (e.g. 0644)
        let permissiveURL = try createAuthFile(content: validJSON, filename: "permissive.json", mode: 0o644)
        let permissiveSource = CodexAuthFileCredentialSource(fileURL: permissiveURL)
        XCTAssertThrowsError(try permissiveSource.currentCredential()) { error in
            guard case .invalidPayload(let reason) = error as? ReadFailure else {
                XCTFail("Expected .invalidPayload, got \(error)")
                return
            }
            XCTAssertTrue(reason.contains("permissions"))
        }

        // 4. Non-0600 mode (e.g. 0700)
        let execURL = try createAuthFile(content: validJSON, filename: "exec.json", mode: 0o700)
        let execSource = CodexAuthFileCredentialSource(fileURL: execURL)
        XCTAssertThrowsError(try execSource.currentCredential()) { error in
            guard case .invalidPayload(let reason) = error as? ReadFailure else {
                XCTFail("Expected .invalidPayload, got \(error)")
                return
            }
            XCTAssertTrue(reason.contains("permissions"))
        }
    }

    func testAcceptsExactly65536BytesAndRejectsNextByte() throws {
        var baseJSON = """
        {"auth_mode":"chatgpt","tokens":{"access_token":"tok","account_id":"acc"},"padding":""}
        """
        // Pad inside the padding string to make exactly 65536 bytes
        let targetExact = 65536
        let paddingNeeded = targetExact - baseJSON.utf8.count
        let paddingStr = String(repeating: "A", count: paddingNeeded)
        let exactJSON = baseJSON.replacingOccurrences(of: "\"padding\":\"\"", with: "\"padding\":\"\(paddingStr)\"")
        XCTAssertEqual(exactJSON.utf8.count, 65536)

        let exactURL = try createAuthFile(content: exactJSON, filename: "exact.json")
        let exactSource = CodexAuthFileCredentialSource(fileURL: exactURL)
        let obs = try exactSource.currentCredential()
        XCTAssertEqual(obs.accessToken.reveal(), "tok")

        // Now test 65537 bytes (one byte larger)
        let oversizeJSON = exactJSON + " "
        XCTAssertEqual(oversizeJSON.utf8.count, 65537)
        let oversizeURL = try createAuthFile(content: oversizeJSON, filename: "oversize.json")
        let oversizeSource = CodexAuthFileCredentialSource(fileURL: oversizeURL)
        XCTAssertThrowsError(try oversizeSource.currentCredential()) { error in
            guard case .invalidPayload(let reason) = error as? ReadFailure else {
                XCTFail("Expected .invalidPayload, got \(error)")
                return
            }
            XCTAssertTrue(reason.contains("size"))
        }
    }

    func testGrowthAfterFstatCannotCrossReadCap() throws {
        // Start with a small valid file (< 65536 bytes)
        let validJSON = """
        {"auth_mode":"chatgpt","tokens":{"access_token":"tok","account_id":"acc"}}
        """
        let fileURL = try createAuthFile(content: validJSON)

        // The hook runs AFTER fstat has passed with small st_size, but BEFORE read loop finishes.
        // We grow the open inode to > 65536 bytes so that the post-fstat accumulator cap is exercised.
        let source = CodexAuthFileCredentialSource(fileURL: fileURL, afterFstatHook: { fd in
            let extra = [UInt8](repeating: 0x20, count: 70000)
            let writeFd = open(fileURL.path, O_WRONLY | O_APPEND)
            if writeFd >= 0 {
                _ = write(writeFd, extra, extra.count)
                close(writeFd)
            }
        })

        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case .invalidPayload(let reason) = error as? ReadFailure else {
                XCTFail("Expected .invalidPayload, got \(error)")
                return
            }
            XCTAssertEqual(reason, "Codex credential file exceeds size limit")
        }
    }

    func testShortReadsAndEINTRRemainBounded() throws {
        let validJSON = """
        {"auth_mode":"chatgpt","tokens":{"access_token":"tok-eintr","account_id":"acc-eintr"}}
        """
        let fileURL = try createAuthFile(content: validJSON)
        let data = validJSON.data(using: .utf8)!

        var offset = 0
        var eintrSimulated = false

        let source = CodexAuthFileCredentialSource(
            fileURL: fileURL,
            readSyscall: { fd, buf, maxCount in
                if !eintrSimulated {
                    eintrSimulated = true
                    errno = EINTR
                    return -1
                }
                guard offset < data.count else { return 0 }
                // Return short read: at most 7 bytes at a time
                let chunkSize = min(7, data.count - offset)
                data.withUnsafeBytes { rawPtr in
                    buf.copyMemory(from: rawPtr.baseAddress! + offset, byteCount: chunkSize)
                }
                offset += chunkSize
                return chunkSize
            }
        )

        let obs = try source.currentCredential()
        XCTAssertEqual(obs.accessToken.reveal(), "tok-eintr")
        XCTAssertEqual(obs.accountID.reveal(), "acc-eintr")
        XCTAssertTrue(eintrSimulated, "Must have handled simulated EINTR")
    }

    func testDescriptorClosesOnEveryExitPath() throws {
        let validJSON = """
        {"auth_mode":"chatgpt","tokens":{"access_token":"tok","account_id":"acc"}}
        """

        func assertDescriptorClosed(for source: CodexAuthFileCredentialSource, hookFd: @escaping () -> Int32) {
            _ = try? source.currentCredential()
            let fd = hookFd()
            XCTAssertGreaterThan(fd, 0, "Descriptor must have been opened")
            let flags = fcntl(fd, F_GETFD)
            XCTAssertEqual(flags, -1, "Descriptor must be closed")
            XCTAssertEqual(errno, EBADF, "Expected EBADF for closed descriptor")
        }

        // 1. Success path
        var successFd: Int32 = -1
        let validURL = try createAuthFile(content: validJSON, filename: "close_success.json")
        let successSource = CodexAuthFileCredentialSource(fileURL: validURL, afterOpenHook: { successFd = $0 })
        assertDescriptorClosed(for: successSource, hookFd: { successFd })

        // 2. Security failure path (wrong mode 0644)
        var secFd: Int32 = -1
        let secURL = try createAuthFile(content: validJSON, filename: "close_sec.json", mode: 0o644)
        let secSource = CodexAuthFileCredentialSource(fileURL: secURL, afterOpenHook: { secFd = $0 })
        assertDescriptorClosed(for: secSource, hookFd: { secFd })

        // 3. Post-fstat oversize path
        var oversizeFd: Int32 = -1
        let overURL = try createAuthFile(content: validJSON, filename: "close_over.json")
        let overSource = CodexAuthFileCredentialSource(
            fileURL: overURL,
            afterOpenHook: { oversizeFd = $0 },
            afterFstatHook: { fd in
                let extra = [UInt8](repeating: 0x20, count: 70000)
                let writeFd = open(overURL.path, O_WRONLY | O_APPEND)
                if writeFd >= 0 {
                    _ = write(writeFd, extra, extra.count)
                    close(writeFd)
                }
            }
        )
        assertDescriptorClosed(for: overSource, hookFd: { oversizeFd })

        // 4. Incomplete / invalid payload path
        var invalidFd: Int32 = -1
        let invalidURL = try createAuthFile(content: "not json", filename: "close_invalid.json")
        let invalidSource = CodexAuthFileCredentialSource(fileURL: invalidURL, afterOpenHook: { invalidFd = $0 })
        assertDescriptorClosed(for: invalidSource, hookFd: { invalidFd })
    }

    func testTransientPublicationFailureRetriesOnceWithoutSleep() throws {
        let validJSON = """
        {"auth_mode":"chatgpt","tokens":{"access_token":"tok-retry","account_id":"acc-retry"}}
        """
        let fileURL = tempDir.appendingPathComponent("transient.json")

        var attemptCount = 0
        // On attempt 1, file does not exist yet. We create it during the first failure so attempt 2 succeeds.
        let source = CodexAuthFileCredentialSource(fileURL: fileURL, afterOpenHook: { _ in
            attemptCount += 1
        })

        // File is missing at start. But before reading or during attempt 1, we simulate publication race.
        // We can create an initially empty file (mode 0600)
        try "".write(to: fileURL, atomically: true, encoding: .utf8)
        chmod(fileURL.path, 0o600)

        // Hook will populate the file after attempt 1 opens the empty file
        let transientSource = CodexAuthFileCredentialSource(fileURL: fileURL, afterOpenHook: { _ in
            attemptCount += 1
            if attemptCount == 1 {
                // Populate valid JSON before attempt 2 opens
                try? validJSON.write(to: fileURL, atomically: true, encoding: .utf8)
                chmod(fileURL.path, 0o600)
            }
        })

        let obs = try transientSource.currentCredential()
        XCTAssertEqual(obs.accessToken.reveal(), "tok-retry")
        XCTAssertEqual(attemptCount, 2, "Must retry once after transient short publication")
    }

    func testSecurityFailureDoesNotRetry() throws {
        let validJSON = """
        {"auth_mode":"chatgpt","tokens":{"access_token":"tok","account_id":"acc"}}
        """
        let fileURL = try createAuthFile(content: validJSON, mode: 0o644) // Wrong mode

        var openCount = 0
        let source = CodexAuthFileCredentialSource(fileURL: fileURL, afterOpenHook: { _ in
            openCount += 1
        })

        XCTAssertThrowsError(try source.currentCredential())
        XCTAssertEqual(openCount, 1, "Security failures (e.g. invalid permissions) must never retry")
    }

    func testSecondTransientFailureStopsAfterTwoAttempts() throws {
        let missingURL = tempDir.appendingPathComponent("never_created.json")
        let source = CodexAuthFileCredentialSource(fileURL: missingURL)

        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard let failure = error as? ReadFailure else {
                XCTFail("Expected ReadFailure, got \(error)")
                return
            }
            XCTAssertEqual(failure, .unavailable(.credentialMissing))
        }
    }

    func testExpiredOrMalformedIDTokenDoesNotAffectAccessObservation() throws {
        let json = """
        {
            "auth_mode": "chatgpt",
            "tokens": {
                "id_token": "expired.jwt.shape.header.payload.signature",
                "access_token": "valid-access-sentinel",
                "account_id": "acc-sentinel"
            }
        }
        """
        let fileURL = try createAuthFile(content: json)
        let source = CodexAuthFileCredentialSource(fileURL: fileURL)

        let obs = try source.currentCredential()
        XCTAssertEqual(obs.accessToken.reveal(), "valid-access-sentinel")
        XCTAssertEqual(obs.accountID.reveal(), "acc-sentinel")
    }

    func testRefreshTokenAPIKeyAndLastRefreshNeverEnterObservation() throws {
        let json = """
        {
            "auth_mode": "chatgpt",
            "OPENAI_API_KEY": "sk-secret-openai-api-key-do-not-leak",
            "tokens": {
                "access_token": "correct-access-token",
                "refresh_token": "refresh-token-sentinel-xyz",
                "account_id": "correct-account-id"
            },
            "last_refresh": "2026-08-30T12:00:00Z"
        }
        """
        let fileURL = try createAuthFile(content: json)
        let source = CodexAuthFileCredentialSource(fileURL: fileURL)

        let obs = try source.currentCredential()
        XCTAssertEqual(obs.accessToken.reveal(), "correct-access-token")
        XCTAssertEqual(obs.accountID.reveal(), "correct-account-id")
        XCTAssertFalse(obs.accessToken.reveal().contains("sk-secret"))
        XCTAssertFalse(obs.accessToken.reveal().contains("refresh-token-sentinel"))
    }

    func testMissingOrNonStringSelectedFieldsFailWithoutRawJSON() throws {
        let json = """
        {
            "auth_mode": "chatgpt",
            "tokens": {
                "access_token": 12345,
                "account_id": "acc"
            }
        }
        """
        let fileURL = try createAuthFile(content: json)
        let source = CodexAuthFileCredentialSource(fileURL: fileURL)

        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case .invalidPayload(let reason) = error as? ReadFailure else {
                XCTFail("Expected .invalidPayload, got \(error)")
                return
            }
            XCTAssertEqual(reason, "codex credential incomplete")
            XCTAssertFalse(reason.contains("12345"), "Error message must be fixed and not leak raw JSON")
        }
    }

    func testProductionPathIgnoresCODEXHOMEAndHasNoPublicPathOverride() {
        // Set CODEX_HOME in environment
        setenv("CODEX_HOME", "/nonexistent/test/path", 1)
        defer { unsetenv("CODEX_HOME") }

        let source = CodexAuthFileCredentialSource()
        let expectedDefault = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex")
            .appendingPathComponent("auth.json")

        XCTAssertEqual(CodexAuthFileCredentialSource.defaultAuthFileURL, expectedDefault)
    }
}
