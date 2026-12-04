import Foundation
import Darwin
import UsageBarDomain
import UsageBarProviders

public final class CodexAuthFileCredentialSource: CodexCredentialSource, Sendable {
    public static let defaultAuthFileURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex")
            .appendingPathComponent("auth.json")
    }()

    public static let maxFileSizeBytes: Int = 65536 // 64 KB

    private let fileURL: URL
    private let expectedUID: uid_t
    private let afterOpenHook: (@Sendable (Int32) -> Void)?
    private let afterFstatHook: (@Sendable (Int32) -> Void)?
    private let readSyscall: (@Sendable (Int32, UnsafeMutableRawPointer, Int) -> Int)?

    /// Production initializer: strictly reads ~/.codex/auth.json for the current user,
    /// without honoring CODEX_HOME or any environment override.
    public init() {
        self.fileURL = Self.defaultAuthFileURL
        self.expectedUID = getuid()
        self.afterOpenHook = nil
        self.afterFstatHook = nil
        self.readSyscall = nil
    }

    /// Internal / test initializer: allows injecting a test file URL, custom expected UID,
    /// hooks, or custom read syscall for bounded execution and error recovery testing.
    init(
        fileURL: URL,
        expectedUID: uid_t = getuid(),
        afterOpenHook: (@Sendable (Int32) -> Void)? = nil,
        afterFstatHook: (@Sendable (Int32) -> Void)? = nil,
        readSyscall: (@Sendable (Int32, UnsafeMutableRawPointer, Int) -> Int)? = nil
    ) {
        self.fileURL = fileURL
        self.expectedUID = expectedUID
        self.afterOpenHook = afterOpenHook
        self.afterFstatHook = afterFstatHook
        self.readSyscall = readSyscall
    }

    private enum AttemptResult {
        case success(CodexCredentialObservation)
        case transientMissing
        case transientIncomplete(String)
        case permanentFailure(ReadFailure)
    }

    public func currentCredential(intent: Intent = .scheduled) throws -> CodexCredentialObservation {
        var lastTransient: AttemptResult?

        // Attempt up to 2 times for transient races (ENOENT, short publication, invalid JSON).
        // Never retry security failures (symlink, non-regular, wrong owner, wrong mode, oversize).
        for _ in 1...2 {
            let result = readCredentialOnce()
            switch result {
            case .success(let obs):
                return obs
            case .permanentFailure(let failure):
                throw failure
            case .transientMissing, .transientIncomplete:
                lastTransient = result
                continue
            }
        }

        switch lastTransient {
        case .transientMissing:
            throw ReadFailure.unavailable(.credentialMissing)
        case .transientIncomplete(let reason):
            throw ReadFailure.invalidPayload(reason)
        case .permanentFailure(let failure):
            throw failure
        case .success, .none:
            throw ReadFailure.unavailable(.credentialMissing)
        }
    }

    private func readCredentialOnce() -> AttemptResult {
        let path = fileURL.path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                return .transientMissing
            } else if err == ELOOP {
                return .permanentFailure(.invalidPayload("Codex credential path is a symlink"))
            } else {
                return .permanentFailure(.transport("Failed to open Codex credential file"))
            }
        }
        defer { close(fd) }

        afterOpenHook?(fd)

        var statBuf = stat()
        if fstat(fd, &statBuf) != 0 {
            return .permanentFailure(.transport("Failed to stat Codex credential descriptor"))
        }

        // Security check: must be a regular file
        guard (statBuf.st_mode & S_IFMT) == S_IFREG else {
            return .permanentFailure(.invalidPayload("Codex credential is not a regular file"))
        }

        // Security check: owner UID must equal getuid() (or expectedUID)
        guard statBuf.st_uid == expectedUID else {
            return .permanentFailure(.invalidPayload("Codex credential file has wrong owner"))
        }

        // Security check: mode must be exactly 0600 (owner read/write only, no group/other bits)
        let filePermissions = statBuf.st_mode & 0o777
        guard filePermissions == 0o600 else {
            return .permanentFailure(.invalidPayload("Codex credential file has invalid permissions"))
        }

        // Security check: size must not be negative or exceed 65536 bytes before allocating
        guard statBuf.st_size >= 0 && statBuf.st_size <= Self.maxFileSizeBytes else {
            return .permanentFailure(.invalidPayload("Codex credential file exceeds size limit"))
        }

        // If file is 0 bytes, treat as transient short publication
        if statBuf.st_size == 0 {
            return .transientIncomplete("codex credential incomplete")
        }

        afterFstatHook?(fd)

        // Bounded read loop from the same opened descriptor
        var data = Data()
        data.reserveCapacity(min(Int(statBuf.st_size), Self.maxFileSizeBytes))
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            let bytesRead: Int
            if let customRead = readSyscall {
                bytesRead = customRead(fd, &chunk, chunk.count)
            } else {
                bytesRead = read(fd, &chunk, chunk.count)
            }
            if bytesRead == 0 {
                break // EOF
            } else if bytesRead < 0 {
                if errno == EINTR {
                    continue
                }
                return .permanentFailure(.transport("Failed to read Codex credential descriptor"))
            }

            // Hard post-fstat accumulator cap
            if data.count + bytesRead > Self.maxFileSizeBytes {
                return .permanentFailure(.invalidPayload("Codex credential file exceeds size limit"))
            }
            data.append(chunk, count: bytesRead)
        }

        guard !data.isEmpty else {
            return .transientIncomplete("codex credential incomplete")
        }

        // Parse JSON
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .transientIncomplete("codex credential incomplete")
        }

        let authMode = (root["auth_mode"] as? String) ?? "chatgpt"

        guard let tokens = root["tokens"] as? [String: Any] else {
            return .transientIncomplete("codex credential incomplete")
        }

        guard let accessTokenStr = tokens["access_token"] as? String, !accessTokenStr.isEmpty else {
            return .transientIncomplete("codex credential incomplete")
        }

        guard let accountIDStr = tokens["account_id"] as? String, !accountIDStr.isEmpty else {
            return .transientIncomplete("codex credential incomplete")
        }

        return .success(CodexCredentialObservation(
            accessToken: SecretString(accessTokenStr),
            accountID: SecretString(accountIDStr),
            authMode: authMode
        ))
    }
}
