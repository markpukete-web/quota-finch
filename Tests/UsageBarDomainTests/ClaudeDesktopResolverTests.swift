import Darwin
import Foundation
import XCTest
import UsageBarDomain
@testable import UsageBarRuntime

final class ClaudeDesktopResolverTests: XCTestCase {
    private var tempBundleDir: URL!
    private var helperURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let realTmp = realpath(FileManager.default.temporaryDirectory.path, &buf) != nil
            ? String(cString: buf)
            : FileManager.default.temporaryDirectory.path
        tempBundleDir = URL(fileURLWithPath: realTmp).appendingPathComponent("resolver-test-\(UUID().uuidString).app")
        let helperDir = tempBundleDir.appendingPathComponent("Contents/Helpers/ClaudeDesktopHelper.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: helperDir, withIntermediateDirectories: true)
        let rawURL = tempBundleDir.appendingPathComponent("Contents/Helpers/ClaudeDesktopHelper.app/Contents/MacOS/claude-desktop-helper")
        // Create executable dummy file
        FileManager.default.createFile(atPath: rawURL.path, contents: Data([0x7f, 0x45, 0x4c, 0x46]), attributes: [.posixPermissions: 0o755])
        helperURL = rawURL.standardizedFileURL
    }

    override func tearDown() {
        super.tearDown()
        if let tempBundleDir {
            try? FileManager.default.removeItem(at: tempBundleDir)
        }
    }

    func testResolverSuccessWithInjectedCodeVerifier() throws {
        let resolver = ClaudeDesktopHelperResolver(
            bundleURL: tempBundleDir,
            codeVerifier: { _ in true }
        )
        let resolved = try resolver.resolveHelperExecutable()
        XCTAssertEqual(resolved.path, helperURL.path)
    }

    func testResolverMissingBinary() {
        try? FileManager.default.removeItem(at: helperURL)
        let resolver = ClaudeDesktopHelperResolver(
            bundleURL: tempBundleDir,
            codeVerifier: { _ in true }
        )
        XCTAssertThrowsError(try resolver.resolveHelperExecutable()) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(reason, .providerBinaryMissing)
        }
    }

    func testResolverNotRegularFileRejected() throws {
        try FileManager.default.removeItem(at: helperURL)
        try FileManager.default.createDirectory(at: helperURL, withIntermediateDirectories: true)
        let resolver = ClaudeDesktopHelperResolver(bundleURL: tempBundleDir, codeVerifier: { _ in true })
        XCTAssertThrowsError(try resolver.resolveHelperExecutable()) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(reason, .providerSpawnFailed("claude_desktop_helper_path_not_regular"))
        }
    }

    func testResolverNotExecutableFile() throws {
        // Remove executable bit
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: helperURL.path)
        let resolver = ClaudeDesktopHelperResolver(
            bundleURL: tempBundleDir,
            codeVerifier: { _ in true }
        )
        XCTAssertThrowsError(try resolver.resolveHelperExecutable()) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(reason, .providerSpawnFailed("claude_desktop_helper_path_not_executable"))
        }
    }

    func testResolverOwnerMismatchRejected() throws {
        let resolver = ClaudeDesktopHelperResolver(
            bundleURL: tempBundleDir,
            lstatFn: { path, buf in
                var s = stat()
                s.st_mode = S_IFREG | 0o755
                s.st_uid = getuid() + 1 // different owner
                buf.pointee = s
                return 0
            },
            codeVerifier: { _ in true }
        )
        XCTAssertThrowsError(try resolver.resolveHelperExecutable()) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(reason, .providerSpawnFailed("claude_desktop_helper_path_owner"))
        }
    }

    func testResolverGroupWritablePermissionsRejected() throws {
        // Add group writable bit (0o775)
        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: helperURL.path)
        let resolver = ClaudeDesktopHelperResolver(
            bundleURL: tempBundleDir,
            codeVerifier: { _ in true }
        )
        XCTAssertThrowsError(try resolver.resolveHelperExecutable()) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(reason, .providerSpawnFailed("claude_desktop_helper_path_writable"))
        }
    }

    func testResolverLeafSymlinkRejected() throws {
        let realFile = tempBundleDir.appendingPathComponent("real-helper")
        FileManager.default.createFile(atPath: realFile.path, contents: Data([0x01]), attributes: [.posixPermissions: 0o755])
        try? FileManager.default.removeItem(at: helperURL)
        try FileManager.default.createSymbolicLink(at: helperURL, withDestinationURL: realFile)

        let resolver = ClaudeDesktopHelperResolver(
            bundleURL: tempBundleDir,
            codeVerifier: { _ in true }
        )
        XCTAssertThrowsError(try resolver.resolveHelperExecutable()) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(reason, .providerSpawnFailed("claude_desktop_helper_path_not_regular"))
        }
    }

    func testResolverDirectoryComponentSymlinkRejected() throws {
        // F11: Symlink Contents/Helpers to a real directory inside the bundle
        let realHelpersDir = tempBundleDir.appendingPathComponent("Contents/RealHelpers")
        let helpersLink = tempBundleDir.appendingPathComponent("Contents/Helpers")
        try FileManager.default.moveItem(at: helpersLink, to: realHelpersDir)
        try FileManager.default.createSymbolicLink(at: helpersLink, withDestinationURL: realHelpersDir)

        let resolver = ClaudeDesktopHelperResolver(
            bundleURL: tempBundleDir,
            codeVerifier: { _ in true }
        )
        XCTAssertThrowsError(try resolver.resolveHelperExecutable()) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(reason, .providerSpawnFailed("claude_desktop_helper_path_symlink"))
        }
    }

    func testResolverStatErrorRejected() throws {
        let resolver = ClaudeDesktopHelperResolver(
            bundleURL: tempBundleDir,
            lstatFn: { path, _ in
                errno = EACCES
                return -1
            },
            codeVerifier: { _ in true }
        )
        XCTAssertThrowsError(try resolver.resolveHelperExecutable()) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(reason, .providerSpawnFailed("claude_desktop_helper_path_stat"))
        }
    }

    func testResolverCodeVerificationFailure() {
        let resolver = ClaudeDesktopHelperResolver(
            bundleURL: tempBundleDir,
            codeVerifier: { _ in false }
        )
        XCTAssertThrowsError(try resolver.resolveHelperExecutable()) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(reason, .providerSpawnFailed("claude_desktop_helper_identity_invalid"))
        }
    }

    func testResolverPathOutsideBundleRejected() throws {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let realTmp = realpath(FileManager.default.temporaryDirectory.path, &buf) != nil
            ? String(cString: buf)
            : FileManager.default.temporaryDirectory.path
        let outsideDir = URL(fileURLWithPath: realTmp).appendingPathComponent("outside-helpers-\(UUID().uuidString)")
        let outsideHelperMacOS = outsideDir.appendingPathComponent("ClaudeDesktopHelper.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: outsideHelperMacOS, withIntermediateDirectories: true)
        let outsideBinary = outsideHelperMacOS.appendingPathComponent("claude-desktop-helper")
        FileManager.default.createFile(atPath: outsideBinary.path, contents: Data([0x7f, 0x45, 0x4c, 0x46]), attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: outsideDir) }

        let helpersDir = tempBundleDir.appendingPathComponent("Contents/Helpers")
        try FileManager.default.removeItem(at: helpersDir)
        try FileManager.default.createSymbolicLink(at: helpersDir, withDestinationURL: outsideDir)

        let resolver = ClaudeDesktopHelperResolver(
            bundleURL: tempBundleDir,
            codeVerifier: { _ in true }
        )
        XCTAssertThrowsError(try resolver.resolveHelperExecutable()) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(reason, .providerSpawnFailed("claude_desktop_helper_path_outside_bundle"))
        }
    }

    func testResolverAncestorWritableRejected() throws {
        // Safe 0755 leaf beneath a 0777 ancestor (Contents/Helpers)
        let helpersDir = tempBundleDir.appendingPathComponent("Contents/Helpers")
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: helpersDir.path)

        let resolver = ClaudeDesktopHelperResolver(
            bundleURL: tempBundleDir,
            codeVerifier: { _ in true }
        )
        XCTAssertThrowsError(try resolver.resolveHelperExecutable()) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(reason, .providerSpawnFailed("claude_desktop_helper_path_ancestor_writable"))
        }
    }

    func testResolverBundleRootWritableRejected() throws {
        // Bundle root itself is writable (0777)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: tempBundleDir.path)

        let resolver = ClaudeDesktopHelperResolver(
            bundleURL: tempBundleDir,
            codeVerifier: { _ in true }
        )
        XCTAssertThrowsError(try resolver.resolveHelperExecutable()) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(reason, .providerSpawnFailed("claude_desktop_helper_path_ancestor_writable"))
        }
    }

    func testResolverAncestorNotDirectoryRejected() throws {
        // Intermediate component is a regular file instead of a directory
        let resolver = ClaudeDesktopHelperResolver(
            bundleURL: tempBundleDir,
            lstatFn: { path, buf in
                let res = lstat(path, buf)
                if res == 0 && path.hasSuffix("Contents/Helpers") {
                    buf.pointee.st_mode = S_IFREG | 0o755
                }
                return res
            },
            codeVerifier: { _ in true }
        )
        XCTAssertThrowsError(try resolver.resolveHelperExecutable()) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(reason, .providerSpawnFailed("claude_desktop_helper_path_ancestor_not_directory"))
        }
    }

    func testResolverBundleRootNotDirectoryRejected() throws {
        // Bundle root itself is not a directory
        let resolver = ClaudeDesktopHelperResolver(
            bundleURL: tempBundleDir,
            lstatFn: { [bundlePath = tempBundleDir.path] path, buf in
                let res = lstat(path, buf)
                if res == 0 && path == bundlePath {
                    buf.pointee.st_mode = S_IFREG | 0o755
                }
                return res
            },
            codeVerifier: { _ in true }
        )
        XCTAssertThrowsError(try resolver.resolveHelperExecutable()) { error in
            guard case ReadFailure.unavailable(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(reason, .providerSpawnFailed("claude_desktop_helper_path_ancestor_not_directory"))
        }
    }
}
