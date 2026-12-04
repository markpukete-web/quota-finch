import XCTest
import Foundation
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class AgyBinaryResolverTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-resolver-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o755
        ])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    func testResolvesInjectedPathWhenValid() throws {
        let binaryURL = tempDir.appendingPathComponent("agy")
        let script = "#!/bin/sh\necho ok\n"
        try script.write(to: binaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        let resolved = try resolver.resolve()
        XCTAssertEqual(resolved.path, binaryURL.resolvingSymlinksInPath().path)
    }

    func testRejectsCanonicalBasenameNotAgy() throws {
        let binaryURL = tempDir.appendingPathComponent("not-agy")
        let script = "#!/bin/sh\necho ok\n"
        try script.write(to: binaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        XCTAssertThrowsError(try resolver.resolve()) { error in
            XCTAssertEqual(error as? ReadFailure, .unavailable(.providerBinaryMissing))
        }
    }

    func testRejectsGroupWritableBinary() throws {
        let binaryURL = tempDir.appendingPathComponent("agy")
        let script = "#!/bin/sh\necho ok\n"
        try script.write(to: binaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: binaryURL.path)

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        XCTAssertThrowsError(try resolver.resolve()) { error in
            XCTAssertEqual(error as? ReadFailure, .unavailable(.providerBinaryMissing))
        }
    }

    func testRejectsWorldWritableBinary() throws {
        let binaryURL = tempDir.appendingPathComponent("agy")
        let script = "#!/bin/sh\necho ok\n"
        try script.write(to: binaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o757], ofItemAtPath: binaryURL.path)

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        XCTAssertThrowsError(try resolver.resolve()) { error in
            XCTAssertEqual(error as? ReadFailure, .unavailable(.providerBinaryMissing))
        }
    }

    func testRejectsWorldWritableContainingDirectory() throws {
        let worldWritableDir = tempDir.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: worldWritableDir, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o777
        ])
        let binaryURL = worldWritableDir.appendingPathComponent("agy")
        let script = "#!/bin/sh\necho ok\n"
        try script.write(to: binaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        let resolver = AgyBinaryResolver(injectedExecutablePath: binaryURL.path, searchPaths: [])
        XCTAssertThrowsError(try resolver.resolve()) { error in
            XCTAssertEqual(error as? ReadFailure, .unavailable(.providerBinaryMissing))
        }
    }

    func testThrowsProviderBinaryMissingWhenNoCandidatesExist() throws {
        let missingPath = tempDir.appendingPathComponent("nonexistent-agy").path
        let resolver = AgyBinaryResolver(injectedExecutablePath: missingPath, searchPaths: [])
        XCTAssertThrowsError(try resolver.resolve()) { error in
            XCTAssertEqual(error as? ReadFailure, .unavailable(.providerBinaryMissing))
        }
    }

    func testFirstHitWins_HigherPriorityInvalidCandidateThrowsRatherThanFallingThroughToValidLowerPriorityCandidate() throws {
        // Candidate 1 (higher priority): exists and named "agy", but is invalid due to group-writable permissions (0o775)
        let invalidBinaryDir = tempDir.appendingPathComponent("invalid-dir")
        try FileManager.default.createDirectory(at: invalidBinaryDir, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o755
        ])
        let invalidBinaryURL = invalidBinaryDir.appendingPathComponent("agy")
        let script = "#!/bin/sh\necho invalid\n"
        try script.write(to: invalidBinaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: invalidBinaryURL.path)

        // Candidate 2 (lower priority): exists and is valid
        let validBinaryDir = tempDir.appendingPathComponent("valid-dir")
        try FileManager.default.createDirectory(at: validBinaryDir, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o755
        ])
        let validBinaryURL = validBinaryDir.appendingPathComponent("agy")
        let validScript = "#!/bin/sh\necho valid\n"
        try validScript.write(to: validBinaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: validBinaryURL.path)

        // Injected path is candidate 1, searchPaths has candidate 2
        let resolver = AgyBinaryResolver(
            injectedExecutablePath: invalidBinaryURL.path,
            searchPaths: [validBinaryURL.path]
        )

        // Plan 6 v9 Decision 3 rule: "First hit wins". First candidate exists, fails validation -> throws immediately.
        XCTAssertThrowsError(try resolver.resolve()) { error in
            XCTAssertEqual(error as? ReadFailure, .unavailable(.providerBinaryMissing))
        }
    }
}

