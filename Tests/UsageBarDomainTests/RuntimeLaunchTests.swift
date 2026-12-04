import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class RuntimeLaunchTests: XCTestCase {
    func testNoArgumentsRunsApp() {
        let decision = RuntimeLaunch.decide(arguments: ["quota-finch"], environment: [:])
        XCTAssertEqual(decision, .runApp)
    }

    func testRemovedFlagsAreRefused() {
        let flags = ["--selftest-loop", "--fetch-now", "--refresh-now"]
        for flag in flags {
            let decision = RuntimeLaunch.decide(arguments: ["quota-finch", flag], environment: [:])
            guard case .refuse(let message, let code) = decision else {
                XCTFail("Expected refuse for \(flag), got \(decision)")
                continue
            }
            XCTAssertEqual(code, 2)
            XCTAssertTrue(message.contains(flag))
            XCTAssertTrue(message.contains("swift test"))
        }
    }

    func testRemovedEnvironmentVariableIsRefused() {
        let decision = RuntimeLaunch.decide(arguments: ["quota-finch"], environment: ["CUB_FORCE_EXPIRED": "1"])
        guard case .refuse(let message, let code) = decision else {
            XCTFail("Expected refuse for CUB_FORCE_EXPIRED, got \(decision)")
            return
        }
        XCTAssertEqual(code, 2)
        XCTAssertTrue(message.contains("CUB_FORCE_EXPIRED"))
        XCTAssertTrue(message.contains("swift test"))
    }

    func testUnrecognisedArgumentIsRefused() {
        let decision = RuntimeLaunch.decide(arguments: ["quota-finch", "--foo-bar"], environment: [:])
        guard case .refuse(let message, let code) = decision else {
            XCTFail("Expected refuse for unknown flag, got \(decision)")
            return
        }
        XCTAssertEqual(code, 2)
        XCTAssertTrue(message.contains("--foo-bar"))
        XCTAssertTrue(message.contains("Supported: no arguments to run the menu bar agent, or --unregister-login-item on its own."))
    }

    func testUnregisterLoginItemAloneDecidesUnregister() {
        let decision = RuntimeLaunch.decide(arguments: ["quota-finch", "--unregister-login-item"], environment: [:])
        XCTAssertEqual(decision, .unregisterLoginItem)
    }

    func testUnregisterLoginItemWithOtherArgumentsIsRefused() {
        let order1 = RuntimeLaunch.decide(arguments: ["quota-finch", "--unregister-login-item", "extra"], environment: [:])
        XCTAssertEqual(order1, .refuse(message: "--unregister-login-item must be the only argument.", code: 2))

        let order2 = RuntimeLaunch.decide(arguments: ["quota-finch", "extra", "--unregister-login-item"], environment: [:])
        XCTAssertEqual(order2, .refuse(message: "--unregister-login-item must be the only argument.", code: 2))
    }

    func testUnregisterLoginItemWithRemovedEnvironmentIsRefused() {
        let decision = RuntimeLaunch.decide(
            arguments: ["quota-finch", "--unregister-login-item"],
            environment: ["CUB_FORCE_EXPIRED": "1"]
        )
        guard case .refuse(let message, let code) = decision else {
            XCTFail("Expected refuse for CUB_FORCE_EXPIRED, got \(decision)")
            return
        }
        XCTAssertEqual(code, 2)
        XCTAssertTrue(message.contains("CUB_FORCE_EXPIRED"))
    }

    func testUnregisterLoginItemWithRemovedFlagIsRefused() {
        let decision = RuntimeLaunch.decide(
            arguments: ["quota-finch", "--unregister-login-item", "--selftest-loop"],
            environment: [:]
        )
        guard case .refuse(let message, let code) = decision else {
            XCTFail("Expected refuse for removed flag, got \(decision)")
            return
        }
        XCTAssertEqual(code, 2)
        XCTAssertTrue(message.contains("--selftest-loop"))
    }

    func testRegisterLaunchDefaultsRegistersTooltipDelayWithoutWritingToPersistentDomain() throws {
        let scratch = try ScratchDefaults()
        defer { scratch.remove() }
        let defaults = scratch.defaults

        RuntimeLaunch.registerLaunchDefaults(into: defaults)

        let registered = defaults.volatileDomain(forName: UserDefaults.registrationDomain)
        XCTAssertEqual(registered["NSInitialToolTipDelay"] as? Int, 300,
                       "NSInitialToolTipDelay must be registered as 300 ms")
        XCTAssertNil(defaults.persistentDomain(forName: scratch.suiteName)?["NSInitialToolTipDelay"],
                      "registerLaunchDefaults must not write to the persistent domain")
    }
}
