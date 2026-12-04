import Foundation

/// A credential observed in ONE logical read.
///
/// The fingerprint is **derived here** from the token it accompanies. There is no
/// parameter for it, so a caller cannot construct a fingerprint for one token
/// beside the bytes of another. Separate `fingerprint()` and `accessToken()`
/// calls would let storage rotate between them; a fingerprint *parameter* would
/// let a caller reintroduce the same mismatch by hand.
public struct ObservedAccessCredential: Sendable {
    public let fingerprint: CredentialFingerprint
    public let accessToken: SecretString
    public let expiresAt: Date?

    public init(accessToken: SecretString, expiresAt: Date?) {
        self.accessToken = accessToken
        self.fingerprint = CredentialFingerprint(of: accessToken)
        self.expiresAt = expiresAt
    }
}

/// Read-only by construction: no `write`, no refresh token, no raw blob. A
/// conforming implementation must read storage **once** and build the observation
/// from that single result.
public protocol ReadOnlyCredentialSource: Sendable {
    func currentCredential(intent: Intent) throws -> ObservedAccessCredential
}

extension ReadOnlyCredentialSource {
    public func currentCredential() throws -> ObservedAccessCredential {
        try currentCredential(intent: .scheduled)
    }
}


/// A process identified by more than its pid. `startTimeMicros` closes the reuse
/// window: a recycled pid would otherwise let a different process answer for a
/// provider.
public struct ProcessHandle: Sendable, Hashable {
    public let pid: Int32
    public let startTime: Date
    public let startTimeMicros: Int64
    public let executablePath: String

    public init(pid: Int32, startTime: Date, startTimeMicros: Int64, executablePath: String) {
        self.pid = pid
        self.startTime = startTime
        self.startTimeMicros = startTimeMicros
        self.executablePath = executablePath
    }
}

/// The closed set of secrets a caller may ask for. Deliberately not an arbitrary
/// flag name: the capability grants access to *this* secret, not to whatever the
/// caller names.
public enum ProcessSecretFlag: Sendable, Equatable {
    case csrfToken
}

public enum ProcessInspectionError: Error, Equatable, Sendable {
    case enumerationFailed(String)
    case processGone
    /// Two occurrences of the same flag. Choosing one silently would pick a value
    /// the process may not be using.
    case duplicateFlag
    case malformedArguments
}

/// Deliberately narrow, and **throwing**.
///
/// No accessor for a whole command line: `language_server`'s argv carries
/// `--csrf_token`, and returning it would make "the CSRF value never reaches a
/// log" discipline rather than structure.
///
/// Every system operation throws, because libproc and sysctl genuinely fail —
/// permissions, process exit, malformed argv. Collapsing those into `[]`, `nil`
/// or `false` would make "Antigravity is not running" indistinguishable from "we
/// could not look", and the card would then state something false.
///
/// **Implementation note for Plan 6:** parse individual argv elements from
/// `KERN_PROCARGS2`. Do **not** join argv into one string first — quoting and
/// argument boundaries are lost, and the accepted forms below become
/// unrecognisable. Accept `--csrf_token VALUE` and `--csrf_token=VALUE`; throw
/// `.duplicateFlag` if the flag appears more than once.
public protocol ProcessEnumerator: Sendable {
    func processes(matchingExecutable path: String) throws -> [ProcessHandle]
    /// `nil` means this process genuinely has no such flag. A throw means we could
    /// not inspect it. Those are different answers.
    func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString?
    /// Whether this exact process — pid AND start time — is still alive.
    func isAlive(_ process: ProcessHandle) throws -> Bool
}

public protocol ListeningPortEnumerator: Sendable {
    func listeningTCPPorts(for process: ProcessHandle) throws -> [Int]
}
