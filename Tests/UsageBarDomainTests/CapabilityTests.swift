import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders

private final class RotatingCredentialSource: ReadOnlyCredentialSource, @unchecked Sendable {
    var token: String
    private(set) var reads = 0
    init(_ token: String) { self.token = token }
    func currentCredential(intent: Intent = .scheduled) throws -> ObservedAccessCredential {
        reads += 1
        return ObservedAccessCredential(accessToken: SecretString(token), expiresAt: nil)
    }
}

final class CapabilityTests: XCTestCase {
    /// The fingerprint is DERIVED inside the initialiser. There is no parameter
    /// for it, so a caller cannot pair a fingerprint for one token with the bytes
    /// of another. An earlier draft took both independently and claimed the
    /// mismatch was "not expressible" — it was, by hand.
    func testFingerprintIsDerivedFromTheTokenItAccompanies() {
        let credential = ObservedAccessCredential(accessToken: SecretString("token-one"), expiresAt: nil)
        XCTAssertEqual(credential.fingerprint, CredentialFingerprint(of: SecretString("token-one")))
        XCTAssertNotEqual(credential.fingerprint, CredentialFingerprint(of: SecretString("token-two")))
    }

    func testOneReadYieldsAMatchedTokenAndFingerprint() throws {
        let source = RotatingCredentialSource("token-one")
        let observed = try source.currentCredential()
        XCTAssertEqual(observed.accessToken.reveal(), "token-one")
        XCTAssertEqual(observed.fingerprint, CredentialFingerprint(of: SecretString("token-one")))
        XCTAssertEqual(source.reads, 1)
    }

    func testARotationBetweenObservationsShowsAsAChangedFingerprint() throws {
        let source = RotatingCredentialSource("token-one")
        let before = try source.currentCredential()
        source.token = "token-two"
        let after = try source.currentCredential()
        XCTAssertNotEqual(before.fingerprint, after.fingerprint)
        XCTAssertEqual(after.accessToken.reveal(), "token-two")
    }

    /// A pid alone can be recycled between enumeration and connection.
    func testProcessIdentityIsPidAndStartTime() {
        let start = Date(timeIntervalSince1970: 1_786_000_000)
        let a = ProcessHandle(pid: 48867, startTime: start, startTimeMicros: 1_786_000_000_000_000, executablePath: "/x/language_server")
        let same = ProcessHandle(pid: 48867, startTime: start, startTimeMicros: 1_786_000_000_000_000, executablePath: "/x/language_server")
        let recycled = ProcessHandle(pid: 48867, startTime: start.addingTimeInterval(60), startTimeMicros: 1_786_000_060_000_000, executablePath: "/x/language_server")
        XCTAssertEqual(a, same)
        XCTAssertNotEqual(a, recycled, "same pid, different start time is a DIFFERENT process")
    }

    func testProcessHandleCarriesExplicitStartTimeMicros() {
        let start = Date(timeIntervalSince1970: 1_786_000_000.123456)
        let handle = ProcessHandle(pid: 1234, startTime: start, startTimeMicros: 1_786_000_000_123_456, executablePath: "/bin/agy")
        XCTAssertEqual(handle.startTimeMicros, 1_786_000_000_123_456)

        let diffMicros = ProcessHandle(pid: 1234, startTime: start, startTimeMicros: 1_786_000_000_123_457, executablePath: "/bin/agy")
        XCTAssertNotEqual(handle, diffMicros, "One microsecond difference must produce distinct ProcessHandle")
    }

    /// A failing enumeration must be distinguishable from an absent provider.
    /// Collapsing both into an empty array produces a specifically false status:
    /// "Antigravity is not running" when in fact we could not look.
    func testEnumerationFailureIsDistinctFromAnAbsentProcess() throws {
        struct Failing: ProcessEnumerator {
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
                throw ProcessInspectionError.enumerationFailed("permission denied")
            }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
            func isAlive(_ process: ProcessHandle) throws -> Bool { false }
        }
        struct Absent: ProcessEnumerator {
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [] }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? { nil }
            func isAlive(_ process: ProcessHandle) throws -> Bool { false }
        }
        XCTAssertThrowsError(try Failing().processes(matchingExecutable: "/x")) { error in
            XCTAssertEqual(error as? ProcessInspectionError, .enumerationFailed("permission denied"))
        }
        XCTAssertEqual(try Absent().processes(matchingExecutable: "/x").count, 0)
    }

    /// A CLOSED set of secrets, not an arbitrary flag name, and no way to obtain
    /// a whole command line at all.
    func testOnlyAClosedSetOfSecretsCanBeRequested() throws {
        struct Stub: ProcessEnumerator {
            func processes(matchingExecutable path: String) throws -> [ProcessHandle] { [] }
            func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? {
                flag == .csrfToken ? SecretString("value") : nil
            }
            func isAlive(_ process: ProcessHandle) throws -> Bool { true }
        }
        let handle = ProcessHandle(pid: 1, startTime: Date(), startTimeMicros: 1_000_000_000, executablePath: "/x")
        XCTAssertEqual(try Stub().secretFlag(.csrfToken, for: handle)?.reveal(), "value")
    }

    func testDefaultCurrentCredentialForwardsScheduledIntent() throws {
        final class IntentCapturingSource: ReadOnlyCredentialSource, @unchecked Sendable {
            var capturedIntent: Intent?
            func currentCredential(intent: Intent) throws -> ObservedAccessCredential {
                capturedIntent = intent
                return ObservedAccessCredential(accessToken: SecretString("tok"), expiresAt: nil)
            }
        }
        let source = IntentCapturingSource()
        _ = try source.currentCredential()
        XCTAssertEqual(source.capturedIntent, .scheduled, "Zero-arg currentCredential() must forward .scheduled intent")
    }

    func testDefaultReadForwardsScheduledIntent() async throws {
        final class IntentCapturingReader: UsageReader, @unchecked Sendable {
            let descriptor: ReaderDescriptor
            var capturedIntent: Intent?
            init(descriptor: ReaderDescriptor) { self.descriptor = descriptor }
            func read(intent: Intent) async throws -> ProviderReading {
                capturedIntent = intent
                return ProviderReading(windows: [], pools: [])
            }
        }
        let desc = try ReaderDescriptor(
            provider: .claude,
            presentation: ProviderPresentation(displayName: "C", compactLabel: "C", accessibilityName: "C", corePool: ClaudeUsageDecoder.subscriptionPoolID),
            source: try SourceID(validating: "claude.usage"),
            sourceDisplayName: "C",
            cost: .free,
            pollInterval: 300,
            minimumInterval: 0
        )
        let reader = IntentCapturingReader(descriptor: desc)
        _ = try await reader.read()
        XCTAssertEqual(reader.capturedIntent, .scheduled, "Zero-arg read() must forward .scheduled intent")
    }

    func testConformerWithSingleRequirementReceivesCallerIntent() throws {
        final class SingleRequirementSource: ReadOnlyCredentialSource, @unchecked Sendable {
            var capturedIntent: Intent?
            func currentCredential(intent: Intent) throws -> ObservedAccessCredential {
                capturedIntent = intent
                return ObservedAccessCredential(accessToken: SecretString("tok"), expiresAt: nil)
            }
        }
        let source = SingleRequirementSource()
        _ = try source.currentCredential(intent: .userInitiated)
        XCTAssertEqual(source.capturedIntent, .userInitiated, "Conformer must receive userInitiated intent passed by caller")
        _ = try source.currentCredential(intent: .wake)
        XCTAssertEqual(source.capturedIntent, .wake, "Conformer must receive wake intent passed by caller")
    }
}
