import Darwin
import Foundation
import XCTest
@testable import UsageBarClaudeDesktopHelperSupport

final class ClaudeDesktopAccessCoreTests: XCTestCase {
    func testAccessModesAndDeadlines() {
        XCTAssertEqual(AccessMode.check.deadlineSeconds, 5)
        XCTAssertFalse(AccessMode.check.allowsInteraction)
        XCTAssertEqual(AccessMode.authorize.deadlineSeconds, 180)
        XCTAssertTrue(AccessMode.authorize.allowsInteraction)
    }

    private final class AccessTestBox: @unchecked Sendable {
        var callSequence: [String] = []
        var queryAttributes: [CFString: Any] = [:]
        var queryCount = 0
        var symbolCount = 0
        var getCount = 0
        var setCount = 0
        var setValues: [Bool] = []
        var fakeDataToReturn: Data? = nil
        var fakeQueryStatus: OSStatus = errSecSuccess
        var priorStateToReturn: DarwinBoolean = DarwinBoolean(true)
        var resolvedSymbol: CFString? = "kSecUseAuthenticationUIFail" as CFString
        var installHandlerResult: Bool = true
    }

    func testExactAttributesAndOrderingCheckMode() {
        let box = AccessTestBox()
        box.fakeDataToReturn = Data(repeating: 0x41, count: 32)
        let outcome = runAccessCheck(
            mode: .check,
            queryFn: { dict, item in
                box.callSequence.append("query")
                box.queryCount += 1
                if let d = dict as? [CFString: Any] { box.queryAttributes = d }
                if let fake = box.fakeDataToReturn { item?.pointee = fake as CFData }
                return box.fakeQueryStatus
            },
            getInteractionFn: { ptr in
                box.callSequence.append("getInteraction")
                box.getCount += 1
                ptr.pointee = box.priorStateToReturn
                return errSecSuccess
            },
            setInteractionFn: { allowed in
                box.callSequence.append("setInteraction(\(allowed))")
                box.setCount += 1
                box.setValues.append(allowed)
                return errSecSuccess
            },
            symbolResolver: {
                box.callSequence.append("symbolResolved")
                box.symbolCount += 1
                return box.resolvedSymbol
            },
            handlerInstaller: {
                box.callSequence.append("handlerInstalled")
                return box.installHandlerResult
            },
            deadlineSeconds: 1
        )

        XCTAssertEqual(box.queryAttributes[kSecAttrService] as? String, "Claude Safe Storage", "checkExactAttributes_service")
        XCTAssertNil(box.queryAttributes[kSecAttrAccount], "checkExactAttributes_accountOmitted")
        XCTAssertEqual(box.queryAttributes[kSecClass] as? String, kSecClassGenericPassword as String, "checkExactAttributes_class")
        XCTAssertEqual(box.queryAttributes[kSecMatchLimit] as? String, kSecMatchLimitOne as String, "checkExactAttributes_matchLimit")
        XCTAssertEqual(box.queryAttributes[kSecReturnData] as? Bool, true, "checkExactAttributes_returnData")
        XCTAssertEqual(box.queryAttributes[kSecUseAuthenticationUI] as? String, "kSecUseAuthenticationUIFail", "checkExactAttributes_uiFailValue")
        XCTAssertNil(box.queryAttributes["kSecUseAuthenticationUIFail" as CFString], "checkExactAttributes_noSentinelKey")
        XCTAssertEqual(box.queryAttributes.count, 5, "checkExactAttributes_countIs5")
        XCTAssertEqual(box.callSequence, [
            "handlerInstalled", "symbolResolved", "getInteraction", "setInteraction(false)", "query", "setInteraction(true)"
        ], "checkExactOrdering_checkMode")
        XCTAssertEqual(outcome, .accessible(0), "checkOutcome_accessible")
        XCTAssertEqual(box.queryCount, 1, "checkOutcome_oneQuery")
    }

    func testExactAttributesAndOrderingAuthorizeMode() {
        let box = AccessTestBox()
        box.fakeDataToReturn = Data(repeating: 0x42, count: 16)
        let outcome = runAccessCheck(
            mode: .authorize,
            queryFn: { dict, item in
                box.callSequence.append("query")
                box.queryCount += 1
                if let d = dict as? [CFString: Any] { box.queryAttributes = d }
                if let fake = box.fakeDataToReturn { item?.pointee = fake as CFData }
                return box.fakeQueryStatus
            },
            getInteractionFn: { ptr in
                box.callSequence.append("getInteraction")
                box.getCount += 1
                ptr.pointee = DarwinBoolean(true)
                return errSecSuccess
            },
            setInteractionFn: { allowed in
                box.callSequence.append("setInteraction(\(allowed))")
                box.setCount += 1
                box.setValues.append(allowed)
                return errSecSuccess
            },
            symbolResolver: {
                box.callSequence.append("symbolResolved")
                box.symbolCount += 1
                return box.resolvedSymbol
            },
            handlerInstaller: {
                box.callSequence.append("handlerInstalled")
                return true
            },
            deadlineSeconds: 1
        )

        XCTAssertNil(box.queryAttributes[kSecUseAuthenticationUI], "authorize_uiKeyOmitted")
        XCTAssertNil(box.queryAttributes["kSecUseAuthenticationUIFail" as CFString], "authorize_noSentinelKey")
        XCTAssertEqual(box.queryAttributes.count, 4, "authorize_countIs4")
        XCTAssertEqual(box.setValues.first, true, "authorize_interactionEnabled")
        XCTAssertEqual(box.callSequence, [
            "handlerInstalled", "getInteraction", "setInteraction(true)", "query", "setInteraction(true)"
        ], "authorize_ordering")
        XCTAssertEqual(outcome, .accessible(0), "authorize_accessible")
    }

    func testPriorStatesRestoration() {
        let box1 = AccessTestBox()
        box1.priorStateToReturn = DarwinBoolean(true)
        box1.fakeDataToReturn = Data(count: 8)
        _ = runAccessCheck(
            mode: .check,
            queryFn: { _, item in item?.pointee = box1.fakeDataToReturn as CFData?; return errSecSuccess },
            getInteractionFn: { ptr in ptr.pointee = box1.priorStateToReturn; return errSecSuccess },
            setInteractionFn: { allowed in box1.setValues.append(allowed); return errSecSuccess },
            symbolResolver: { "kSecUseAuthenticationUIFail" as CFString },
            handlerInstaller: { true },
            deadlineSeconds: 1
        )
        XCTAssertEqual(box1.setValues, [false, true], "priorState_trueRestored")

        let box2 = AccessTestBox()
        box2.priorStateToReturn = DarwinBoolean(false)
        box2.fakeDataToReturn = Data(count: 8)
        _ = runAccessCheck(
            mode: .authorize,
            queryFn: { _, item in item?.pointee = box2.fakeDataToReturn as CFData?; return errSecSuccess },
            getInteractionFn: { ptr in ptr.pointee = box2.priorStateToReturn; return errSecSuccess },
            setInteractionFn: { allowed in box2.setValues.append(allowed); return errSecSuccess },
            symbolResolver: { "kSecUseAuthenticationUIFail" as CFString },
            handlerInstaller: { true },
            deadlineSeconds: 1
        )
        XCTAssertEqual(box2.setValues, [true, false], "priorState_falseRestored")
    }

    func testPreconditionPostQueryRestoreFailsNeverAccessible() {
        let box = AccessTestBox()
        let outcome = runAccessCheck(
            mode: .check,
            queryFn: { _, item in
                box.queryCount += 1
                item?.pointee = Data(repeating: 0x41, count: 16) as CFData
                return errSecSuccess
            },
            getInteractionFn: { ptr in ptr.pointee = DarwinBoolean(true); return errSecSuccess },
            setInteractionFn: { _ in
                box.setCount += 1
                return box.setCount == 1 ? errSecSuccess : errSecCoreFoundationUnknown
            },
            symbolResolver: { "kSecUseAuthenticationUIFail" as CFString },
            handlerInstaller: { true },
            deadlineSeconds: 1
        )
        XCTAssertEqual(box.queryCount, 1)
        XCTAssertEqual(box.setCount, 2)
        XCTAssertEqual(outcome, .interactionRestoreFailed(errSecCoreFoundationUnknown), "precondition_postQueryRestoreFails_neverAccessible")
    }

    func testPreconditionInitialSetFailsRestoresPrior() {
        let box = AccessTestBox()
        let outcome = runAccessCheck(
            mode: .check,
            queryFn: { _, _ in box.queryCount += 1; return errSecSuccess },
            getInteractionFn: { ptr in box.getCount += 1; ptr.pointee = DarwinBoolean(true); return errSecSuccess },
            setInteractionFn: { allowed in
                box.setCount += 1
                box.setValues.append(allowed)
                return box.setCount == 1 ? errSecInternalComponent : errSecSuccess
            },
            symbolResolver: { box.symbolCount += 1; return "kSecUseAuthenticationUIFail" as CFString },
            handlerInstaller: { true },
            deadlineSeconds: 1
        )
        XCTAssertEqual(box.queryCount, 0)
        XCTAssertEqual(box.setValues, [false, true])
        XCTAssertEqual(outcome, .interactionControlFailed(errSecInternalComponent))
        XCTAssertEqual(outcome.token, "interaction-control-failed")
    }

    func testQueryStatusMappings() {
        let cases: [(OSStatus, String)] = [
            (errSecItemNotFound, "missing"),
            (errSecAuthFailed, "permission-required"),
            (errSecInteractionNotAllowed, "permission-required"),
            (errSecUserCanceled, "declined"),
            (-99999, "other")
        ]

        for (status, expectedToken) in cases {
            let outcome = runAccessCheck(
                mode: .check,
                queryFn: { _, _ in status },
                getInteractionFn: { ptr in ptr.pointee = DarwinBoolean(true); return errSecSuccess },
                setInteractionFn: { _ in errSecSuccess },
                symbolResolver: { "kSecUseAuthenticationUIFail" as CFString },
                handlerInstaller: { true }
            )
            XCTAssertEqual(outcome.token, expectedToken, "Status \(status) must map to \(expectedToken)")
            XCTAssertEqual(outcome.statusCode, status)
        }
    }

    func testInvalidDataFromKeychain() {
        // Empty data
        let emptyOutcome = runAccessCheck(
            mode: .check,
            queryFn: { _, itemPtr in
                itemPtr?.pointee = Data() as CFTypeRef
                return errSecSuccess
            },
            getInteractionFn: { ptr in ptr.pointee = DarwinBoolean(true); return errSecSuccess },
            setInteractionFn: { _ in errSecSuccess },
            symbolResolver: { "kSecUseAuthenticationUIFail" as CFString },
            handlerInstaller: { true }
        )
        XCTAssertEqual(emptyOutcome.token, "invalid-data")

        // Oversized data (> 1024 bytes)
        let oversizedOutcome = runAccessCheck(
            mode: .check,
            queryFn: { _, itemPtr in
                itemPtr?.pointee = Data(repeating: 0x41, count: 1025) as CFTypeRef
                return errSecSuccess
            },
            getInteractionFn: { ptr in ptr.pointee = DarwinBoolean(true); return errSecSuccess },
            setInteractionFn: { _ in errSecSuccess },
            symbolResolver: { "kSecUseAuthenticationUIFail" as CFString },
            handlerInstaller: { true }
        )
        XCTAssertEqual(oversizedOutcome.token, "invalid-data")

        // Non-Data CFTypeRef (e.g. CFBoolean)
        let nonDataOutcome = runAccessCheck(
            mode: .check,
            queryFn: { _, itemPtr in
                itemPtr?.pointee = kCFBooleanTrue
                return errSecSuccess
            },
            getInteractionFn: { ptr in ptr.pointee = DarwinBoolean(true); return errSecSuccess },
            setInteractionFn: { _ in errSecSuccess },
            symbolResolver: { "kSecUseAuthenticationUIFail" as CFString },
            handlerInstaller: { true }
        )
        XCTAssertEqual(nonDataOutcome.token, "invalid-data")
    }

    func testInteractionControlAndRestoreFailures() {
        // Handler installer failure
        let handlerFail = runAccessCheck(
            mode: .check,
            handlerInstaller: { false }
        )
        XCTAssertEqual(handlerFail.token, "interaction-control-failed")

        // Get interaction failure
        let getFail = runAccessCheck(
            mode: .check,
            getInteractionFn: { _ in -1 },
            handlerInstaller: { true }
        )
        XCTAssertEqual(getFail.token, "interaction-control-failed")

        // Set interaction failure on initial set
        let setFail = runAccessCheck(
            mode: .check,
            getInteractionFn: { ptr in ptr.pointee = DarwinBoolean(true); return errSecSuccess },
            setInteractionFn: { _ in -2 },
            symbolResolver: { "kSecUseAuthenticationUIFail" as CFString },
            handlerInstaller: { true }
        )
        XCTAssertEqual(setFail.token, "interaction-restore-failed")

        // Suppression unavailable
        let suppressionFail = runAccessCheck(
            mode: .check,
            getInteractionFn: { ptr in ptr.pointee = DarwinBoolean(true); return errSecSuccess },
            setInteractionFn: { _ in errSecSuccess },
            symbolResolver: { nil },
            handlerInstaller: { true }
        )
        XCTAssertEqual(suppressionFail.token, "suppression-unavailable")
    }

    func testSyntheticSecretNonleak() {
        let secretMarker = "SYNTHETIC_LEAK_SECRET_KEY_MATERIAL_12345"
        var stdoutCaptured = ""
        var stderrCaptured = ""

        let exitCode = dispatchAccessCLI(
            args: ["claude-desktop-access", "--check"],
            runCheck: { _ in
                runAccessCheck(
                    mode: .check,
                    queryFn: { _, item in
                        item?.pointee = Data(secretMarker.utf8) as CFData
                        return errSecSuccess
                    },
                    getInteractionFn: { ptr in ptr.pointee = DarwinBoolean(true); return errSecSuccess },
                    setInteractionFn: { _ in errSecSuccess },
                    symbolResolver: { "kSecUseAuthenticationUIFail" as CFString },
                    handlerInstaller: { true },
                    deadlineSeconds: 1
                )
            },
            printOutput: { stdoutCaptured += $0 },
            printError: { stderrCaptured += $0 }
        )

        XCTAssertEqual(exitCode, 0, "nonleak_exitCodeZero")
        XCTAssertEqual(stdoutCaptured, "accessible 0", "nonleak_exactOutputFormat")
        XCTAssertFalse(stdoutCaptured.contains(secretMarker), "nonleak_noSecretInStdout")
        XCTAssertFalse(stderrCaptured.contains(secretMarker), "nonleak_noSecretInStderr")
    }

    func testCLIArgumentDispatch() {
        func checkCLI(args: [String], expectedCode: Int32, shouldCallCheck: Bool, name: String) {
            var checkCalls = 0
            var errCaptured = ""
            var outCaptured = ""
            let code = dispatchAccessCLI(
                args: args,
                runCheck: { _ in
                    checkCalls += 1
                    return .accessible(0)
                },
                printOutput: { outCaptured += $0 },
                printError: { errCaptured += $0 }
            )
            let callsMatch = shouldCallCheck ? (checkCalls == 1) : (checkCalls == 0)
            XCTAssertEqual(code, expectedCode, "\(name)_exitCode")
            XCTAssertTrue(callsMatch, "\(name)_callsMatch")
            if !shouldCallCheck {
                XCTAssertTrue(errCaptured.contains("Usage: claude-desktop-access"), "\(name)_usagePrinted")
            }
        }

        checkCLI(args: [], expectedCode: 2, shouldCallCheck: false, name: "cli_noArgs")
        checkCLI(args: ["claude-desktop-access"], expectedCode: 2, shouldCallCheck: false, name: "cli_oneArg")
        checkCLI(args: ["claude-desktop-access", "--bogus"], expectedCode: 2, shouldCallCheck: false, name: "cli_bogusFlag")
        checkCLI(args: ["claude-desktop-access", "--check", "extra"], expectedCode: 2, shouldCallCheck: false, name: "cli_extraArgs")
        checkCLI(args: ["claude-desktop-access", "--check"], expectedCode: 0, shouldCallCheck: true, name: "cli_validCheck")
        checkCLI(args: ["claude-desktop-access", "--authorize"], expectedCode: 0, shouldCallCheck: true, name: "cli_validAuthorize")
    }
}
