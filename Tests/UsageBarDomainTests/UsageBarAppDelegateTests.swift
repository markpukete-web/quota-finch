import XCTest
import AppKit
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class UsageBarAppDelegateTests: XCTestCase {
    func testApplicationShouldTerminateReturnsTerminateLater() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-delegate-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let resolver = AgyBinaryResolver(injectedExecutablePath: nil, searchPaths: [])
        let launcher = FakeProcessLauncher()
        let store = FakeChildOwnershipStore()
        let procEnum = SupervisorFakeProcessEnumerator()
        let portEnum = SupervisorFakeListeningPortEnumerator()
        let client = FakeLoopbackClient()

        let supervisor = AgyChildSupervisor(
            resolver: resolver,
            launcher: launcher,
            ownershipStore: store,
            processEnumerator: procEnum,
            portEnumerator: portEnum,
            loopbackClient: client
        )

        let delegate = UsageBarAppDelegate(supervisor: supervisor)
        let reply = delegate.applicationShouldTerminate(NSApplication.shared)
        XCTAssertEqual(reply, .terminateLater)
    }
}
