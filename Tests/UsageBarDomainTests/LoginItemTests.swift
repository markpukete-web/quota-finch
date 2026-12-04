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

final class LoginItemTests: XCTestCase {
    private var scratch: ScratchDefaults!
    private var defaults: UserDefaults!
    private var diagnostics: TestDiagnostics!

    override func setUpWithError() throws {
        try super.setUpWithError()
        scratch = try ScratchDefaults()
        defaults = scratch.defaults
        diagnostics = TestDiagnostics()
    }

    override func tearDownWithError() throws {
        scratch.remove()
        scratch = nil
        defaults = nil
        diagnostics = nil
        try super.tearDownWithError()
    }

    // MARK: - Task 1 Step 1: logName and failureLine

    func testLoginItemStatusLogNames() {
        XCTAssertEqual(LoginItemStatus.enabled.logName, "enabled")
        XCTAssertEqual(LoginItemStatus.requiresApproval.logName, "requires-approval")
        XCTAssertEqual(LoginItemStatus.notRegistered.logName, "not-registered")
        XCTAssertEqual(LoginItemStatus.notFound.logName, "not-found")
        XCTAssertEqual(LoginItemStatus.unknown(7).logName, "unknown(7)")
    }

    func testFailureLineWithDetail() {
        let line = LoginItemError.failureLine(action: "first-launch", detail: "TestDomain 42: Operation denied")
        XCTAssertEqual(line, "login-item action=first-launch outcome=failed detail=\"TestDomain 42: Operation denied\"")
    }

    func testFailureLineWithEmptyDetail() {
        let line = LoginItemError.failureLine(action: "first-launch", detail: "")
        XCTAssertEqual(line, "login-item action=first-launch outcome=failed")
    }

    // MARK: - Task 1 Step 2: registerOnce

    func testRegisterOnceDoesNothingWhenKeyAlreadySet() {
        defaults.set(true, forKey: LoginItemFirstLaunch.offeredKey)
        let fake = FakeLoginItemState(status: .notRegistered)

        let result = LoginItemFirstLaunch.registerOnce(control: fake.makeControl(), defaults: defaults, diagnostics: diagnostics)

        XCTAssertNil(result)
        XCTAssertEqual(fake.registerCallCount, 0)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
        XCTAssertTrue(diagnostics.infoMessages.isEmpty)
    }

    func testRegisterOnceWhenEnabled() {
        let fake = FakeLoginItemState(status: .enabled)

        let result = LoginItemFirstLaunch.registerOnce(control: fake.makeControl(), defaults: defaults, diagnostics: diagnostics)

        XCTAssertNil(result)
        XCTAssertEqual(fake.registerCallCount, 0)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
        XCTAssertEqual(diagnostics.infoMessages, ["login-item action=first-launch outcome=already-enabled"])
    }

    func testRegisterOnceWhenRequiresApproval() {
        let fake = FakeLoginItemState(status: .requiresApproval)

        let result = LoginItemFirstLaunch.registerOnce(control: fake.makeControl(), defaults: defaults, diagnostics: diagnostics)

        XCTAssertNil(result)
        XCTAssertEqual(fake.registerCallCount, 0)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
        XCTAssertEqual(diagnostics.infoMessages, ["login-item action=first-launch outcome=requires-approval"])
    }

    func testRegisterOnceWhenNotRegisteredRegisters() {
        let fake = FakeLoginItemState(status: .notRegistered)

        let result = LoginItemFirstLaunch.registerOnce(control: fake.makeControl(), defaults: defaults, diagnostics: diagnostics)

        XCTAssertNil(result)
        XCTAssertEqual(fake.registerCallCount, 1)
        XCTAssertEqual(fake.status, .enabled)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
        XCTAssertEqual(diagnostics.infoMessages, ["login-item action=first-launch outcome=registered status=enabled"])
    }

    func testRegisterOnceWhenNotFoundRegisters() {
        let fake = FakeLoginItemState(status: .notFound)

        let result = LoginItemFirstLaunch.registerOnce(control: fake.makeControl(), defaults: defaults, diagnostics: diagnostics)

        XCTAssertNil(result)
        XCTAssertEqual(fake.registerCallCount, 1)
        XCTAssertEqual(fake.status, .enabled)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
        XCTAssertEqual(diagnostics.infoMessages, ["login-item action=first-launch outcome=registered status=enabled"])
    }

    func testRegisterOnceWhenRegisterThrows() {
        let testError = NSError(domain: "TestDomain", code: 13, userInfo: [NSLocalizedDescriptionKey: "denied by user"])
        let fake = FakeLoginItemState(status: .notRegistered)
        fake.registerError = testError

        let result = LoginItemFirstLaunch.registerOnce(control: fake.makeControl(), defaults: defaults, diagnostics: diagnostics)

        XCTAssertEqual(result, "TestDomain 13: denied by user")
        XCTAssertEqual(fake.registerCallCount, 1)
        XCTAssertNil(defaults.object(forKey: LoginItemFirstLaunch.offeredKey), "Key must remain absent on failure")
        XCTAssertEqual(
            diagnostics.infoMessages,
            ["login-item action=first-launch outcome=failed detail=\"TestDomain 13: denied by user\""]
        )
    }

    func testRegisterOnceWhenUnknownStatus() {
        let fake = FakeLoginItemState(status: .unknown(7))

        let result = LoginItemFirstLaunch.registerOnce(control: fake.makeControl(), defaults: defaults, diagnostics: diagnostics)

        XCTAssertNil(result)
        XCTAssertEqual(fake.registerCallCount, 0)
        XCTAssertNil(defaults.object(forKey: LoginItemFirstLaunch.offeredKey), "Key must remain absent on unknown status")
        XCTAssertEqual(diagnostics.infoMessages, ["login-item action=first-launch outcome=unknown-status raw=7"])
    }

    // MARK: - Task 2: CoordinatorStatusItem Login Item Integration

    @MainActor
    private func makeStatusItem(
        control: LoginItemControl? = nil,
        firstLaunchError: String? = nil,
        customDefaults: UserDefaults? = nil
    ) -> CoordinatorStatusItem {
        let (item, _, _) = RenderProbe.makeHarness(
            now: Date(),
            pinned: [.claude],
            userDefaults: customDefaults ?? defaults,
            loginItem: control,
            diagnostics: diagnostics,
            loginItemFirstLaunchError: firstLaunchError
        )
        return item
    }

    // Rows of setOpenAtLogin table

    @MainActor
    func testSetOpenAtLoginOnWhenNotRegisteredCallsRegister() {
        let fake = FakeLoginItemState(status: .notRegistered)
        let statusItem = makeStatusItem(control: fake.makeControl())

        statusItem.setOpenAtLogin(true)

        XCTAssertEqual(fake.registerCallCount, 1)
        XCTAssertEqual(fake.unregisterCallCount, 0)
        XCTAssertEqual(fake.status, .enabled)
        XCTAssertEqual(statusItem.loginItemStatus, .enabled)
        XCTAssertNil(statusItem.loginItemError)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
    }

    @MainActor
    func testSetOpenAtLoginOnWhenNotFoundCallsRegister() {
        let fake = FakeLoginItemState(status: .notFound)
        let statusItem = makeStatusItem(control: fake.makeControl())

        statusItem.setOpenAtLogin(true)

        XCTAssertEqual(fake.registerCallCount, 1)
        XCTAssertEqual(fake.unregisterCallCount, 0)
        XCTAssertEqual(fake.status, .enabled)
        XCTAssertEqual(statusItem.loginItemStatus, .enabled)
        XCTAssertNil(statusItem.loginItemError)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
    }

    @MainActor
    func testSetOpenAtLoginOnWhenEnabledCallsNothing() {
        let fake = FakeLoginItemState(status: .enabled)
        let statusItem = makeStatusItem(control: fake.makeControl())

        statusItem.setOpenAtLogin(true)

        XCTAssertEqual(fake.registerCallCount, 0)
        XCTAssertEqual(fake.unregisterCallCount, 0)
        XCTAssertEqual(fake.status, .enabled)
        XCTAssertEqual(statusItem.loginItemStatus, .enabled)
        XCTAssertNil(statusItem.loginItemError)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
    }

    @MainActor
    func testSetOpenAtLoginOnWhenRequiresApprovalCallsNothing() {
        let fake = FakeLoginItemState(status: .requiresApproval)
        let statusItem = makeStatusItem(control: fake.makeControl())

        statusItem.setOpenAtLogin(true)

        XCTAssertEqual(fake.registerCallCount, 0)
        XCTAssertEqual(fake.unregisterCallCount, 0)
        XCTAssertEqual(fake.status, .requiresApproval)
        XCTAssertEqual(statusItem.loginItemStatus, .requiresApproval)
        XCTAssertNil(statusItem.loginItemError)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
    }

    @MainActor
    func testSetOpenAtLoginOnWhenUnknownCallsNothing() {
        let fake = FakeLoginItemState(status: .unknown(42))
        let statusItem = makeStatusItem(control: fake.makeControl())

        statusItem.setOpenAtLogin(true)

        XCTAssertEqual(fake.registerCallCount, 0)
        XCTAssertEqual(fake.unregisterCallCount, 0)
        XCTAssertEqual(fake.status, .unknown(42))
        XCTAssertEqual(statusItem.loginItemStatus, .unknown(42))
        XCTAssertNil(statusItem.loginItemError)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
    }

    @MainActor
    func testSetOpenAtLoginOffWhenEnabledCallsUnregister() {
        let fake = FakeLoginItemState(status: .enabled)
        let statusItem = makeStatusItem(control: fake.makeControl())

        statusItem.setOpenAtLogin(false)

        XCTAssertEqual(fake.registerCallCount, 0)
        XCTAssertEqual(fake.unregisterCallCount, 1)
        XCTAssertEqual(fake.status, .notRegistered)
        XCTAssertEqual(statusItem.loginItemStatus, .notRegistered)
        XCTAssertNil(statusItem.loginItemError)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
    }

    @MainActor
    func testSetOpenAtLoginOffWhenRequiresApprovalCallsUnregister() {
        let fake = FakeLoginItemState(status: .requiresApproval)
        let statusItem = makeStatusItem(control: fake.makeControl())

        statusItem.setOpenAtLogin(false)

        XCTAssertEqual(fake.registerCallCount, 0)
        XCTAssertEqual(fake.unregisterCallCount, 1)
        XCTAssertEqual(fake.status, .notRegistered)
        XCTAssertEqual(statusItem.loginItemStatus, .notRegistered)
        XCTAssertNil(statusItem.loginItemError)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
    }

    @MainActor
    func testSetOpenAtLoginOffWhenNotRegisteredCallsNothing() {
        let fake = FakeLoginItemState(status: .notRegistered)
        let statusItem = makeStatusItem(control: fake.makeControl())

        statusItem.setOpenAtLogin(false)

        XCTAssertEqual(fake.registerCallCount, 0)
        XCTAssertEqual(fake.unregisterCallCount, 0)
        XCTAssertEqual(fake.status, .notRegistered)
        XCTAssertEqual(statusItem.loginItemStatus, .notRegistered)
        XCTAssertNil(statusItem.loginItemError)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
    }

    @MainActor
    func testSetOpenAtLoginOffWhenNotFoundCallsNothing() {
        let fake = FakeLoginItemState(status: .notFound)
        let statusItem = makeStatusItem(control: fake.makeControl())

        statusItem.setOpenAtLogin(false)

        XCTAssertEqual(fake.registerCallCount, 0)
        XCTAssertEqual(fake.unregisterCallCount, 0)
        XCTAssertEqual(fake.status, .notFound)
        XCTAssertEqual(statusItem.loginItemStatus, .notFound)
        XCTAssertNil(statusItem.loginItemError)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
    }

    @MainActor
    func testSetOpenAtLoginOffWhenUnknownCallsNothing() {
        let fake = FakeLoginItemState(status: .unknown(42))
        let statusItem = makeStatusItem(control: fake.makeControl())

        statusItem.setOpenAtLogin(false)

        XCTAssertEqual(fake.registerCallCount, 0)
        XCTAssertEqual(fake.unregisterCallCount, 0)
        XCTAssertEqual(fake.status, .unknown(42))
        XCTAssertEqual(statusItem.loginItemStatus, .unknown(42))
        XCTAssertNil(statusItem.loginItemError)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
    }

    // S2 Sequence

    @MainActor
    func testS2SequenceManualSettingsChoicePreventsSubsequentFirstLaunchRegistration() {
        let fake = FakeLoginItemState(status: .notRegistered)
        fake.registerError = NSError(domain: "TestDomain", code: 1, userInfo: [NSLocalizedDescriptionKey: "initial fail"])

        // Initial launch throws, key stays absent
        let firstLaunchErr = LoginItemFirstLaunch.registerOnce(control: fake.makeControl(), defaults: defaults, diagnostics: diagnostics)
        XCTAssertNotNil(firstLaunchErr)
        XCTAssertNil(defaults.object(forKey: LoginItemFirstLaunch.offeredKey))

        // Create status item, clear register error, and toggle on then off
        fake.registerError = nil
        let statusItem = makeStatusItem(control: fake.makeControl())

        statusItem.setOpenAtLogin(true)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
        XCTAssertEqual(fake.status, .enabled)

        statusItem.setOpenAtLogin(false)
        XCTAssertTrue(defaults.bool(forKey: LoginItemFirstLaunch.offeredKey))
        XCTAssertEqual(fake.status, .notRegistered)

        // Subsequent launch: registerOnce makes zero register calls
        let registerCallsBefore = fake.registerCallCount
        let secondLaunchErr = LoginItemFirstLaunch.registerOnce(control: fake.makeControl(), defaults: defaults, diagnostics: diagnostics)
        XCTAssertNil(secondLaunchErr)
        XCTAssertEqual(fake.registerCallCount, registerCallsBefore)
    }

    // S3 Handoff

    @MainActor
    func testS3HandoffFirstLaunchErrorToSettingsModel() {
        let fake = FakeLoginItemState(status: .notRegistered)
        fake.registerError = NSError(domain: "TestLoginDomain", code: 7, userInfo: [NSLocalizedDescriptionKey: "denied"])

        let firstLaunchErr = LoginItemFirstLaunch.registerOnce(control: fake.makeControl(), defaults: defaults, diagnostics: diagnostics)
        XCTAssertEqual(firstLaunchErr, "TestLoginDomain 7: denied")
        XCTAssertTrue(diagnostics.infoMessages.contains("login-item action=first-launch outcome=failed detail=\"TestLoginDomain 7: denied\""))

        let statusItem = makeStatusItem(control: fake.makeControl(), firstLaunchError: firstLaunchErr)
        XCTAssertEqual(
            statusItem.loginItemError,
            "Could not add Quota Finch to Login Items when it first ran: TestLoginDomain 7: denied"
        )
    }

    // Settings Throw Tests

    @MainActor
    func testSettingsRegisterFailureSetsErrorAndLogsFailureLine() {
        let fake = FakeLoginItemState(status: .notRegistered)
        fake.registerError = NSError(domain: "TestDomain", code: 5, userInfo: [NSLocalizedDescriptionKey: "fail on"])
        let statusItem = makeStatusItem(control: fake.makeControl())

        statusItem.setOpenAtLogin(true)

        XCTAssertEqual(statusItem.loginItemError, "Could not turn on Open at login: TestDomain 5: fail on")
        XCTAssertEqual(diagnostics.infoMessages, ["login-item action=settings-on outcome=failed detail=\"TestDomain 5: fail on\""])
        XCTAssertNil(defaults.object(forKey: LoginItemFirstLaunch.offeredKey), "Failure must leave key absent")
    }

    @MainActor
    func testSettingsUnregisterFailureSetsErrorAndLogsFailureLine() {
        let fake = FakeLoginItemState(status: .enabled)
        fake.unregisterError = NSError(domain: "TestDomain", code: 6, userInfo: [NSLocalizedDescriptionKey: "fail off"])
        let statusItem = makeStatusItem(control: fake.makeControl())

        statusItem.setOpenAtLogin(false)

        XCTAssertEqual(statusItem.loginItemError, "Could not turn off Open at login: TestDomain 6: fail off")
        XCTAssertEqual(diagnostics.infoMessages, ["login-item action=settings-off outcome=failed detail=\"TestDomain 6: fail off\""])
        XCTAssertNil(defaults.object(forKey: LoginItemFirstLaunch.offeredKey), "Failure must leave key absent")
    }

    // Refresh and Open Settings

    @MainActor
    func testRefreshLoginItemStatusUpdatesStatus() {
        let fake = FakeLoginItemState(status: .notRegistered)
        let statusItem = makeStatusItem(control: fake.makeControl())
        XCTAssertEqual(statusItem.loginItemStatus, .notRegistered)

        fake.setStatus(.enabled)
        statusItem.refreshLoginItemStatus()
        XCTAssertEqual(statusItem.loginItemStatus, .enabled)
    }

    @MainActor
    func testOpenLoginItemSettingsCallsControl() {
        let fake = FakeLoginItemState(status: .requiresApproval)
        let statusItem = makeStatusItem(control: fake.makeControl())

        statusItem.openLoginItemSettings()
        XCTAssertEqual(fake.openSystemSettingsCallCount, 1)
    }

    // MARK: - Task 3: unregisterForUninstall

    func testUnregisterForUninstallWhenNotRegisteredDoesNothing() {
        let fake = FakeLoginItemState(status: .notRegistered)
        let control = fake.makeControl()

        let output = control.unregisterForUninstall()

        XCTAssertEqual(fake.unregisterCallCount, 0)
        XCTAssertEqual(output.exitCode, 0)
        XCTAssertEqual(output.message, "quota-finch: not registered as a login item")
    }

    func testUnregisterForUninstallWhenEnabledSucceeds() {
        let fake = FakeLoginItemState(status: .enabled)
        let control = fake.makeControl()

        let output = control.unregisterForUninstall()

        XCTAssertEqual(fake.unregisterCallCount, 1)
        XCTAssertEqual(output.exitCode, 0)
        XCTAssertEqual(output.message, "quota-finch: removed the login item (it was enabled)")
    }

    func testUnregisterForUninstallWhenEnabledThrows() {
        let fake = FakeLoginItemState(status: .enabled)
        fake.unregisterError = NSError(domain: "TestDomain", code: 4, userInfo: [NSLocalizedDescriptionKey: "fail"])
        let control = fake.makeControl()

        let output = control.unregisterForUninstall()

        XCTAssertEqual(fake.unregisterCallCount, 1)
        XCTAssertEqual(output.exitCode, 1)
        XCTAssertEqual(output.message, "quota-finch: could not remove the login item (it was enabled): TestDomain 4: fail")
    }

    func testUnregisterForUninstallWhenRequiresApprovalSucceeds() {
        let fake = FakeLoginItemState(status: .requiresApproval)
        let control = fake.makeControl()

        let output = control.unregisterForUninstall()

        XCTAssertEqual(fake.unregisterCallCount, 1)
        XCTAssertEqual(output.exitCode, 0)
        XCTAssertEqual(output.message, "quota-finch: removed the login item (it was requires-approval)")
    }

    func testUnregisterForUninstallWhenRequiresApprovalThrows() {
        let fake = FakeLoginItemState(status: .requiresApproval)
        fake.unregisterError = NSError(domain: "TestDomain", code: 4, userInfo: [NSLocalizedDescriptionKey: "fail"])
        let control = fake.makeControl()

        let output = control.unregisterForUninstall()

        XCTAssertEqual(fake.unregisterCallCount, 1)
        XCTAssertEqual(output.exitCode, 1)
        XCTAssertEqual(output.message, "quota-finch: could not remove the login item (it was requires-approval): TestDomain 4: fail")
    }

    func testUnregisterForUninstallWhenNotFoundSucceeds() {
        let fake = FakeLoginItemState(status: .notFound)
        let control = fake.makeControl()

        let output = control.unregisterForUninstall()

        XCTAssertEqual(fake.unregisterCallCount, 1)
        XCTAssertEqual(output.exitCode, 0)
        XCTAssertEqual(output.message, "quota-finch: removed the login item (it was not-found)")
        XCTAssertFalse(output.message.contains("not registered"))
    }

    func testUnregisterForUninstallWhenNotFoundThrows() {
        let fake = FakeLoginItemState(status: .notFound)
        fake.unregisterError = NSError(domain: "TestDomain", code: 4, userInfo: [NSLocalizedDescriptionKey: "fail"])
        let control = fake.makeControl()

        let output = control.unregisterForUninstall()

        XCTAssertEqual(fake.unregisterCallCount, 1)
        XCTAssertEqual(output.exitCode, 1)
        XCTAssertEqual(output.message, "quota-finch: could not remove the login item (it was not-found): TestDomain 4: fail")
        XCTAssertFalse(output.message.contains("not registered"))
    }

    func testUnregisterForUninstallWhenUnknownSucceeds() {
        let fake = FakeLoginItemState(status: .unknown(7))
        let control = fake.makeControl()

        let output = control.unregisterForUninstall()

        XCTAssertEqual(fake.unregisterCallCount, 1)
        XCTAssertEqual(output.exitCode, 0)
        XCTAssertEqual(output.message, "quota-finch: removed the login item (it was unknown(7))")
    }

    func testUnregisterForUninstallWhenUnknownThrows() {
        let fake = FakeLoginItemState(status: .unknown(7))
        fake.unregisterError = NSError(domain: "TestDomain", code: 4, userInfo: [NSLocalizedDescriptionKey: "fail"])
        let control = fake.makeControl()

        let output = control.unregisterForUninstall()

        XCTAssertEqual(fake.unregisterCallCount, 1)
        XCTAssertEqual(output.exitCode, 1)
        XCTAssertEqual(output.message, "quota-finch: could not remove the login item (it was unknown(7)): TestDomain 4: fail")
    }
}

private final class FakeLoginItemState: @unchecked Sendable {
    private let lock = NSLock()
    private var _status: LoginItemStatus
    private var _registerCallCount = 0
    private var _unregisterCallCount = 0
    private var _openSystemSettingsCallCount = 0
    var registerError: Error?
    var unregisterError: Error?

    init(status: LoginItemStatus) {
        self._status = status
    }

    var status: LoginItemStatus {
        lock.lock(); defer { lock.unlock() }; return _status
    }

    func setStatus(_ newStatus: LoginItemStatus) {
        lock.lock(); defer { lock.unlock() }; _status = newStatus
    }

    var registerCallCount: Int {
        lock.lock(); defer { lock.unlock() }; return _registerCallCount
    }

    var unregisterCallCount: Int {
        lock.lock(); defer { lock.unlock() }; return _unregisterCallCount
    }

    var openSystemSettingsCallCount: Int {
        lock.lock(); defer { lock.unlock() }; return _openSystemSettingsCallCount
    }

    func makeControl() -> LoginItemControl {
        LoginItemControl(
            status: { [weak self] in
                guard let self else { return .notRegistered }
                return self.status
            },
            register: { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self._registerCallCount += 1
                let err = self.registerError
                self.lock.unlock()
                if let err { throw err }
                self.setStatus(.enabled)
            },
            unregister: { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self._unregisterCallCount += 1
                let err = self.unregisterError
                self.lock.unlock()
                if let err { throw err }
                self.setStatus(.notRegistered)
            },
            openSystemSettings: { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self._openSystemSettingsCallCount += 1
                self.lock.unlock()
            }
        )
    }
}

