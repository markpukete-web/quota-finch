import XCTest
import Foundation
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

private final class TestDiagnostics: RuntimeDiagnostics, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [CoordinatorDiagnosticEvent] = []
    private var _infoMessages: [String] = []

    var events: [CoordinatorDiagnosticEvent] {
        lock.lock(); defer { lock.unlock() }; return _events
    }

    var infoMessages: [String] {
        lock.lock(); defer { lock.unlock() }; return _infoMessages
    }

    func record(_ event: CoordinatorDiagnosticEvent) {
        lock.lock(); defer { lock.unlock() }; _events.append(event)
    }

    func logInfo(_ message: String) {
        lock.lock(); defer { lock.unlock() }; _infoMessages.append(message)
    }
}

final class ClaudeSourceSettingTests: XCTestCase {
    private var scratch: ScratchDefaults!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        scratch = try ScratchDefaults()
        defaults = scratch.defaults
    }

    override func tearDown() {
        scratch?.remove()
        scratch = nil
        defaults = nil
        super.tearDown()
    }

    // Test 1: absent -> .absent, effective .cli
    func testReadAbsent() {
        let read = ClaudeSourceSetting.read(defaults)
        XCTAssertEqual(read, .absent)
        XCTAssertEqual(read.effective, .cli)
    }

    // Test 2: each raw value -> .recognised(...)
    func testReadRecognised() {
        for source in ClaudeSource.allCases {
            defaults.set(source.rawValue, forKey: ClaudeSourceSetting.key)
            let read = ClaudeSourceSetting.read(defaults)
            XCTAssertEqual(read, .recognised(source))
            XCTAssertEqual(read.effective, source)
        }
    }

    // Test 3: "bogus" -> .unrecognised; defaults.set(42, forKey:) -> .unrecognised (wrong type is not absent)
    func testReadUnrecognised() {
        defaults.set("bogus", forKey: ClaudeSourceSetting.key)
        XCTAssertEqual(ClaudeSourceSetting.read(defaults), .unrecognised)
        XCTAssertEqual(ClaudeSourceSetting.read(defaults).effective, .cli)

        defaults.set(42, forKey: ClaudeSourceSetting.key)
        XCTAssertEqual(ClaudeSourceSetting.read(defaults), .unrecognised)
        XCTAssertEqual(ClaudeSourceSetting.read(defaults).effective, .cli)

        defaults.set(Data([0x01]), forKey: ClaudeSourceSetting.key)
        XCTAssertEqual(ClaudeSourceSetting.read(defaults), .unrecognised)
        XCTAssertEqual(ClaudeSourceSetting.read(defaults).effective, .cli)
    }

    // Test 4: resolve on .unrecognised logs exactly one info line equal to the fixed text; on .absent and .recognised logs nothing
    func testResolveDiagnostics() {
        let diagUnrecognised = TestDiagnostics()
        defaults.set("bogus", forKey: ClaudeSourceSetting.key)
        let resolvedBogus = ClaudeSourceSetting.resolve(defaults, diagnostics: diagUnrecognised)
        XCTAssertEqual(resolvedBogus, .cli)
        XCTAssertEqual(
            diagUnrecognised.infoMessages,
            ["Claude source setting has an unrecognised value; using Claude Code CLI"]
        )

        let diagAbsent = TestDiagnostics()
        defaults.removeObject(forKey: ClaudeSourceSetting.key)
        let resolvedAbsent = ClaudeSourceSetting.resolve(defaults, diagnostics: diagAbsent)
        XCTAssertEqual(resolvedAbsent, .cli)
        XCTAssertTrue(diagAbsent.infoMessages.isEmpty)

        let diagRecognised = TestDiagnostics()
        defaults.set(ClaudeSource.desktop.rawValue, forKey: ClaudeSourceSetting.key)
        let resolvedDesktop = ClaudeSourceSetting.resolve(defaults, diagnostics: diagRecognised)
        XCTAssertEqual(resolvedDesktop, .desktop)
        XCTAssertTrue(diagRecognised.infoMessages.isEmpty)
    }

    // Test 5: write then read round-trips both values
    func testWriteReadRoundTrip() {
        for source in ClaudeSource.allCases {
            ClaudeSourceSetting.write(source, to: defaults)
            XCTAssertEqual(ClaudeSourceSetting.read(defaults), .recognised(source))
            XCTAssertEqual(ClaudeSourceSetting.read(defaults).effective, source)
        }
    }

    // Test 6: ClaudeSource.cli.rawValue equals the CLI reader's descriptor source and .desktop.rawValue == ClaudeDesktopUsageReader.defaultDescriptor.source.rawValue
    func testDescriptorSourceAgreement() {
        XCTAssertEqual(ClaudeSource.cli.rawValue, ClaudeUsageReader.defaultDescriptor.source.rawValue)
        XCTAssertEqual(ClaudeSource.desktop.rawValue, ClaudeDesktopUsageReader.defaultDescriptor.source.rawValue)
    }
}
