import XCTest
import Security
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class KeychainCredentialSourceTests: XCTestCase {
    private func makeKeychainJSON(
        accessToken: String = "sk-ant-acc-12345",
        refreshToken: String? = "sk-ant-ref-secret-sentinel-xyz",
        expiresAt: Double? = 1_786_000_000_000
    ) -> Data {
        var oauth: [String: Any] = [
            "accessToken": accessToken
        ]
        if let refreshToken {
            oauth["refreshToken"] = refreshToken
        }
        if let expiresAt {
            oauth["expiresAt"] = expiresAt
        }
        let root: [String: Any] = [
            "claudeAiOauth": oauth,
            "extraField": "ignored"
        ]
        return try! JSONSerialization.data(withJSONObject: root)
    }

    private final class Box: @unchecked Sendable {
        var count = 0
    }

    func testExactlyOneKeychainCallPerObservation() throws {
        let box = Box()
        let data = makeKeychainJSON(accessToken: "tok_1")

        let source = KeychainReadOnlyCredentialSource(service: "test-service") { query, item in
            box.count += 1
            item?.pointee = data as CFData
            return errSecSuccess
        }

        let cred = try source.currentCredential()
        XCTAssertEqual(box.count, 1)
        XCTAssertEqual(cred.accessToken.reveal(), "tok_1")
    }

    func testNoCachingBetweenConsecutiveCalls() throws {
        let box = Box()
        let source = KeychainReadOnlyCredentialSource(service: "test-service") { query, item in
            box.count += 1
            let token = box.count == 1 ? "token_A" : "token_B"
            let data = self.makeKeychainJSON(accessToken: token)
            item?.pointee = data as CFData
            return errSecSuccess
        }

        let first = try source.currentCredential()
        XCTAssertEqual(first.accessToken.reveal(), "token_A")
        XCTAssertEqual(first.fingerprint, CredentialFingerprint(of: SecretString("token_A")))

        let second = try source.currentCredential()
        XCTAssertEqual(second.accessToken.reveal(), "token_B", "Must not cache across observations on the same source")
        XCTAssertEqual(second.fingerprint, CredentialFingerprint(of: SecretString("token_B")))
        XCTAssertEqual(box.count, 2, "Must perform two distinct keychain calls")
    }

    func testFingerprintMatchesObservedToken() throws {
        let data = makeKeychainJSON(accessToken: "tok_unique_999")
        let source = KeychainReadOnlyCredentialSource(service: "test-service") { query, item in
            item?.pointee = data as CFData
            return errSecSuccess
        }

        let cred = try source.currentCredential()
        let expectedFingerprint = CredentialFingerprint(of: SecretString("tok_unique_999"))
        XCTAssertEqual(cred.fingerprint, expectedFingerprint)
    }

    func testRefreshTokenFieldNeverSurfacesInOutputOrErrors() throws {
        let sentinelSecret = "sk-ant-ref-secret-sentinel-xyz"
        let data = makeKeychainJSON(accessToken: "tok_safe", refreshToken: sentinelSecret)

        let source = KeychainReadOnlyCredentialSource(service: "test-service") { query, item in
            item?.pointee = data as CFData
            return errSecSuccess
        }

        let cred = try source.currentCredential()
        XCTAssertEqual(cred.accessToken.reveal(), "tok_safe")
        XCTAssertFalse(cred.accessToken.description.contains(sentinelSecret))
        XCTAssertFalse(cred.accessToken.debugDescription.contains(sentinelSecret))
        XCTAssertFalse(cred.fingerprint.description.contains(sentinelSecret))
    }

    func testNotFoundMapsToCredentialMissing() {
        let source = KeychainReadOnlyCredentialSource(service: "test-service") { query, item in
            return errSecItemNotFound
        }

        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.unavailable(let reason) = error else {
                XCTFail("Expected unavailable, got \(error)")
                return
            }
            XCTAssertEqual(reason, .credentialMissing)
        }
    }

    /// -128 is `errSecUserCanceled`: the dialog appeared and Mark chose Deny. Reported on
    /// 2026-09-02, where it fell through to the generic transport branch and the popover lost the
    /// "Authorise Access" button, which only renders for an `.unavailable` authorisation reason —
    /// so declining once removed the control that reverses the decision.
    func testUserCancelledMapsToAuthorisationDeclinedNotTransport() {
        let source = KeychainReadOnlyCredentialSource(service: "test-service") { query, item in
            return errSecUserCanceled
        }

        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.unavailable(let reason) = error else {
                XCTFail("A declined dialog must stay .unavailable so the row keeps its button and normal cadence, got \(error)")
                return
            }
            XCTAssertEqual(reason, .authorizationDeclined)
        }
    }

    func testOtherKeychainErrorMapsToTransportErrorDistinctFromMissing() {
        let source = KeychainReadOnlyCredentialSource(service: "test-service") { query, item in
            return errSecParam
        }

        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.transport(let msg) = error else {
                XCTFail("Expected transport error distinct from credentialMissing, got \(error)")
                return
            }
            XCTAssertTrue(msg.contains("\(errSecParam)"))
        }
    }

    func testMalformedJSONMapsToInvalidPayload() {
        let badData = "{}".data(using: .utf8)!
        let source = KeychainReadOnlyCredentialSource(service: "test-service") { query, item in
            item?.pointee = badData as CFData
            return errSecSuccess
        }

        XCTAssertThrowsError(try source.currentCredential()) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload, got \(error)")
                return
            }
        }
    }

    func testScheduledReadFailsLegacyAuthenticationUI() throws {
        final class QueryBox: @unchecked Sendable {
            var query: [String: Any]?
        }
        let box = QueryBox()
        let data = makeKeychainJSON(accessToken: "tok_1")
        let source = KeychainReadOnlyCredentialSource(service: "test-service") { query, item in
            box.query = query as? [String: Any]
            item?.pointee = data as CFData
            return errSecSuccess
        }

        _ = try source.currentCredential(intent: .scheduled)
        XCTAssertNotNil(box.query)
        XCTAssertEqual(
            box.query?[kSecUseAuthenticationUI as String] as? String,
            "u_AuthUIF", // Runtime value of kSecUseAuthenticationUIFail.
            "Scheduled reads must fail rather than raise legacy keychain ACL UI"
        )
        XCTAssertNil(
            box.query?[kSecUseAuthenticationContext as String],
            "The LocalAuthentication context does not govern this legacy keychain ACL"
        )
    }

    func testWakeReadFailsLegacyAuthenticationUI() throws {
        final class QueryBox: @unchecked Sendable {
            var query: [String: Any]?
        }
        let box = QueryBox()
        let data = makeKeychainJSON(accessToken: "tok_1")
        let source = KeychainReadOnlyCredentialSource(service: "test-service") { query, item in
            box.query = query as? [String: Any]
            item?.pointee = data as CFData
            return errSecSuccess
        }

        _ = try source.currentCredential(intent: .wake)
        XCTAssertNotNil(box.query)
        XCTAssertEqual(
            box.query?[kSecUseAuthenticationUI as String] as? String,
            "u_AuthUIF", // Runtime value of kSecUseAuthenticationUIFail.
            "Wake reads must fail rather than raise legacy keychain ACL UI"
        )
        XCTAssertNil(
            box.query?[kSecUseAuthenticationContext as String],
            "The LocalAuthentication context does not govern this legacy keychain ACL"
        )
    }

    /// Reversed on 2026-09-06. Clicking Refresh used to allow the keychain dialog so the user
    /// could re-grant access, but the grant does not survive: Claude Code rewrites the item with
    /// `security add-generic-password -U`, which replaces the ACL, so the next token refresh drops
    /// this app again. Mark clicked Refresh four minutes after a rewrite and got a passcode prompt
    /// for a grant that would have lasted hours. The /usr/bin/security fallback reads the same item
    /// without a prompt, so the dialog bought nothing and cost the acceptance bar.
    func testUserInitiatedReadSuppressesUI() throws {
        final class QueryBox: @unchecked Sendable {
            var query: [String: Any]?
        }
        let box = QueryBox()
        let data = makeKeychainJSON(accessToken: "tok_1")
        let source = KeychainReadOnlyCredentialSource(service: "test-service") { query, item in
            box.query = query as? [String: Any]
            item?.pointee = data as CFData
            return errSecSuccess
        }

        _ = try source.currentCredential(intent: .userInitiated)
        XCTAssertNotNil(box.query)
        XCTAssertNotNil(
            box.query?[kSecUseAuthenticationUI as String],
            "User-initiated reads must suppress the dialog like every other intent"
        )
    }

    /// Measured on 2026-09-02: with `SecKeychainSetUserInteractionAllowed(false)` the real item
    /// returned `errSecAuthFailed` (-25293), not the `errSecInteractionNotAllowed` (-25308) the
    /// documented path implies. Without this mapping -25293 falls through to the generic transport
    /// branch, which is a retryable fault — trading a visible popup for a silent retry loop.
    func testAuthFailedMapsToAuthorizationNeededNotAskedNotTransport() {
        let source = KeychainReadOnlyCredentialSource(
            service: "test-service",
            queryFunction: { _, _ in errSecAuthFailed }
        )

        XCTAssertThrowsError(try source.currentCredential(intent: .scheduled)) { error in
            if case ReadFailure.transport = error {
                XCTFail("errSecAuthFailed must NOT be reported as a retryable transport error")
                return
            }
            guard case ReadFailure.unavailable(let reason) = error else {
                XCTFail("Expected ReadFailure.unavailable, got \(error)")
                return
            }
            XCTAssertEqual(reason, .authorizationNeededNotAsked)
            if case .credentialMissing = reason {
                XCTFail("Must NOT be reported as credentialMissing")
            }
        }
    }

    /// -25293 now means the same thing on every intent, because every intent suppresses the
    /// dialog. Injected helper returns nil, ensuring hermeticity without invoking /usr/bin/security.
    func testAuthFailedOnUserInitiatedReadIsAuthorizationNeeded() {
        let source = KeychainReadOnlyCredentialSource(
            service: "test-service",
            queryFunction: { _, _ in errSecAuthFailed }
        )

        XCTAssertThrowsError(try source.currentCredential(intent: .userInitiated)) { error in
            guard case ReadFailure.unavailable(let reason) = error else {
                XCTFail("Expected ReadFailure.unavailable, got \(error)")
                return
            }
            XCTAssertEqual(reason, .authorizationNeededNotAsked)
        }
    }

    /// `SecKeychainSetUserInteractionAllowed` is a process-global boolean, so overlapping lookups
    /// corrupt each other: a scheduled read can suppress a user-initiated read the user is waiting
    /// on, and two scheduled reads can re-enable interaction while the other is still mid-lookup.
    /// The lookup is therefore serialised. This asserts that directly — if two lookups are ever
    /// inside `queryFunction` at once, `maxObserved` exceeds 1.
    func testKeychainLookupsAreSerialisedAcrossOverlappingIntents() {
        final class Concurrency: @unchecked Sendable {
            private let lock = NSLock()
            private var current = 0
            private(set) var maxObserved = 0

            func enter() {
                lock.lock()
                current += 1
                maxObserved = max(maxObserved, current)
                lock.unlock()
            }

            func leave() {
                lock.lock()
                current -= 1
                lock.unlock()
            }
        }

        let concurrency = Concurrency()
        let data = makeKeychainJSON(accessToken: "tok_concurrent")

        let source = KeychainReadOnlyCredentialSource(service: "test-service") { _, item in
            concurrency.enter()
            // Widen the window so genuine overlap would be observed rather than missed by luck.
            Thread.sleep(forTimeInterval: 0.002)
            item?.pointee = data as CFData
            concurrency.leave()
            return errSecSuccess
        }

        let intents: [Intent] = [.scheduled, .userInitiated, .wake]
        DispatchQueue.concurrentPerform(iterations: 60) { index in
            _ = try? source.currentCredential(intent: intents[index % intents.count])
        }

        XCTAssertEqual(
            concurrency.maxObserved,
            1,
            "Lookups touching the process-global interaction setting must never overlap"
        )
    }

    func testInteractionNotAllowedMapsToAuthorizationNeededNotAsked() {
        let source = KeychainReadOnlyCredentialSource(
            service: "test-service",
            queryFunction: { query, item in errSecInteractionNotAllowed }
        )

        XCTAssertThrowsError(try source.currentCredential(intent: .scheduled)) { error in
            guard case ReadFailure.unavailable(let reason) = error else {
                XCTFail("Expected ReadFailure.unavailable, got \(error)")
                return
            }
            XCTAssertEqual(reason, .authorizationNeededNotAsked)
            if case .credentialMissing = reason {
                XCTFail("Must NOT be reported as credentialMissing")
            }
            if case ReadFailure.transport = error {
                XCTFail("Must NOT be reported as transport error")
            }
        }
    }

    private struct MockFallbackSource: ReadOnlyCredentialSource {
        let credential: ObservedAccessCredential
        func currentCredential(intent: Intent) throws -> ObservedAccessCredential {
            credential
        }
    }

    private struct FailingFallbackSource: ReadOnlyCredentialSource {
        let error: Error
        func currentCredential(intent: Intent) throws -> ObservedAccessCredential {
            throw error
        }
    }

    /// Hermetic recovery test verifying that an ACL refusal recovers when the fallback source returns
    /// valid credential data, across both scheduled and userInitiated intents.
    func testACLRefusalRecoversThroughFallbackSource() throws {
        let expected = ObservedAccessCredential(accessToken: SecretString("tok_recovered"), expiresAt: nil)
        let source = KeychainReadOnlyCredentialSource(
            service: "Claude Code-credentials",
            queryFunction: { _, _ in errSecInteractionNotAllowed },
            fallbackSource: MockFallbackSource(credential: expected)
        )

        for intent in [Intent.scheduled, .userInitiated] {
            let credential = try source.currentCredential(intent: intent)
            XCTAssertEqual(
                credential.accessToken.reveal(),
                "tok_recovered",
                "Recovery must yield a usable token when the framework refuses a \(intent) read"
            )
        }
    }

    /// Hermetic error test verifying that fallback source failure propagates cleanly.
    func testACLRefusalWithFailingFallbackSourceThrowsError() {
        let source = KeychainReadOnlyCredentialSource(
            service: "Claude Code-credentials",
            queryFunction: { _, _ in errSecInteractionNotAllowed },
            fallbackSource: FailingFallbackSource(error: ReadFailure.invalidPayload("Bad payload"))
        )

        XCTAssertThrowsError(try source.currentCredential(intent: .scheduled)) { error in
            guard case ReadFailure.invalidPayload = error else {
                XCTFail("Expected invalidPayload, got \(error)")
                return
            }
        }
    }

    /// F7: Injects and asserts setter(false), query, setter(true) in order for scheduled/wake/user intents,
    /// and asserts the exact query flag is present.
    func testUserInteractionSetterCalledInOrderWithExactQueryFlagForEveryIntent() throws {
        for intent in [Intent.scheduled, .wake, .userInitiated] {
            final class Tracker: @unchecked Sendable {
                var events: [String] = []
                var capturedQuery: [String: Any]?
            }
            let tracker = Tracker()
            let data = makeKeychainJSON(accessToken: "tok_f7")

            let source = KeychainReadOnlyCredentialSource(
                service: "Claude Code-credentials",
                queryFunction: { query, item in
                    tracker.events.append("query")
                    tracker.capturedQuery = query as? [String: Any]
                    item?.pointee = data as CFData
                    return errSecSuccess
                },
                userInteractionSetter: { allowed in
                    tracker.events.append("setter(\(allowed))")
                }
            )

            let credential = try source.currentCredential(intent: intent)
            XCTAssertEqual(credential.accessToken.reveal(), "tok_f7")
            XCTAssertEqual(
                tracker.events,
                ["setter(false)", "query", "setter(true)"],
                "Must call setter(false), query, setter(true) in order for \(intent)"
            )
            let authUI = tracker.capturedQuery?[kSecUseAuthenticationUI as String] as? String
            XCTAssertEqual(
                authUI,
                "u_AuthUIF",
                "Must include exact kSecUseAuthenticationUIFail ('u_AuthUIF') in query for \(intent)"
            )
        }
    }

    /// Live integration test skipped unconditionally pending Job 2 adoption of DefaultSecurityProcessRunner
    /// from keychain-shellout. Unbounded preflight probe removed to guarantee tests never hang on keychain or security.
    func testACLRefusalRecoversThroughSecurityTool() throws {
        throw XCTSkip("Live keychain integration deferred pending Job 2 adoption of bounded process runner")
    }

}
