import Foundation
@testable import UsageBarCore

/// Credential storage that never touches a keychain.
///
/// `staleRead` is the important part: it reproduces the `SecItemCopyMatching`
/// behaviour that caused the P1 defect, where a read after a write returns the
/// process's cached pre-write copy. Any code that re-reads storage mid-lifecycle
/// will therefore get the *old* refresh token, and the tests will catch it.
final class FakeCredentialStorage: CredentialStorage {
    var stored: Data
    var staleRead: Data?
    var readError: Error?
    var writeError: Error?

    private(set) var readCount = 0
    private(set) var writeCount = 0

    init(stored: Data) {
        self.stored = stored
    }

    func read() throws -> Data {
        readCount += 1
        if let readError { throw readError }
        return staleRead ?? stored
    }

    func write(_ data: Data) throws {
        writeCount += 1
        if let writeError { throw writeError }
        stored = data
    }
}

/// Synchronous fake transport. Records every request so tests can assert exactly
/// which refresh token was sent.
final class FakeTransport: HTTPTransport {
    var handler: (URLRequest) -> Result<HTTPReply, Error>
    private(set) var requests: [URLRequest] = []

    init(handler: @escaping (URLRequest) -> Result<HTTPReply, Error> = { _ in .success(HTTPReply(status: 200, body: Data())) }) {
        self.handler = handler
    }

    func send(_ request: URLRequest, completion: @escaping (Result<HTTPReply, Error>) -> Void) {
        requests.append(request)
        completion(handler(request))
    }

    /// The `refresh_token` field of each POST body, in order.
    var sentRefreshTokens: [String] {
        requests.compactMap { request in
            guard
                let body = request.httpBody,
                let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            else { return nil }
            return json["refresh_token"] as? String
        }
    }
}

final class TestClock: Clock {
    var now: Date

    init(now: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.now = now
    }

    func advance(_ interval: TimeInterval) {
        now = now.addingTimeInterval(interval)
    }
}

/// Stands in for the on-disk safety file. Survives being handed to a second
/// `TokenRefresher`, which is how "restart" is simulated.
final class InMemorySafetyStateStore: SafetyStateStore {
    var state: RefreshSafetyState

    init(state: RefreshSafetyState = RefreshSafetyState()) {
        self.state = state
    }

    func load() -> RefreshSafetyState { state }
    func save(_ state: RefreshSafetyState) { self.state = state }
}

// MARK: - Builders

enum Fixture {
    /// A credential blob including an unknown field, so merge-preservation is tested
    /// rather than assumed.
    static func blob(
        access: String,
        refresh: String,
        expiresAt: Date,
        unknownField: String = "must-survive"
    ) -> Data {
        let root: [String: Any] = [
            "claudeAiOauth": [
                "accessToken": access,
                "refreshToken": refresh,
                "expiresAt": expiresAt.timeIntervalSince1970 * 1000,
                "subscriptionType": "pro",
                "scopes": ["user:inference", "user:profile"],
                "someFutureField": unknownField,
            ],
        ]
        return try! JSONSerialization.data(withJSONObject: root)
    }

    static func tokenResponse(access: String, refresh: String?, expiresIn: Double = 28800) -> Data {
        var payload: [String: Any] = ["access_token": access, "expires_in": expiresIn]
        if let refresh { payload["refresh_token"] = refresh }
        return try! JSONSerialization.data(withJSONObject: payload)
    }

    static func unknownField(in blob: Data) -> String? {
        guard
            let root = try? JSONSerialization.jsonObject(with: blob) as? [String: Any],
            let oauth = root["claudeAiOauth"] as? [String: Any]
        else { return nil }
        return oauth["someFutureField"] as? String
    }
}
