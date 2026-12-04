import Foundation

// The seams that make the refresh state machine testable without a keychain, a
// network, or a live credential rotation. Every one has a real implementation used
// by the app and a fake used by the tests.

// MARK: - Clock

public protocol Clock {
    var now: Date { get }
}

public struct SystemClock: Clock {
    public init() {}
    public var now: Date { Date() }
}

// MARK: - Credential storage

public protocol CredentialStorage {
    func read() throws -> Data
    func write(_ data: Data) throws
}

// MARK: - HTTP

public struct HTTPReply {
    public let status: Int
    public let body: Data
    public let headers: [String: String]

    public init(status: Int, body: Data, headers: [String: String] = [:]) {
        self.status = status
        self.body = body
        self.headers = headers
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

public protocol HTTPTransport {
    func send(_ request: URLRequest, completion: @escaping (Result<HTTPReply, Error>) -> Void)
}

public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest, completion: @escaping (Result<HTTPReply, Error>) -> Void) {
        session.dataTask(with: request) { data, response, error in
            if let error {
                completion(.failure(error))
                return
            }
            let http = response as? HTTPURLResponse
            var headers: [String: String] = [:]
            for (key, value) in http?.allHeaderFields ?? [:] {
                if let key = key as? String, let value = value as? String { headers[key] = value }
            }
            completion(.success(HTTPReply(status: http?.statusCode ?? 0, body: data ?? Data(), headers: headers)))
        }.resume()
    }
}

// MARK: - Refresh safety state

/// Throttle, circuit-breaker and lock-out state.
public struct RefreshSafetyState: Codable, Equatable {
    public var lastAttempt: Date?
    public var consecutiveFailures: Int
    /// When the breaker last tripped, so it can go half-open rather than staying
    /// shut forever after a transient outage.
    public var circuitOpenedAt: Date?
    /// Set when the server rotated our refresh token but the new credential could
    /// not be persisted. Terminal: the previous token is presumed consumed and must
    /// never be sent again, no matter how much time passes or how often we restart.
    public var lockedOutReason: String?
    /// SHA-256 of the refresh token that became unsafe — **never the token itself.**
    ///
    /// This is what makes the lock-out escapable by the remedy we actually tell the
    /// user to perform. `claude auth login` cannot reach into this file, so without a
    /// fingerprint the app stayed locked out forever even after the user had done
    /// exactly what the popover asked. Comparing fingerprints lets a genuinely
    /// different credential clear it, while the same one keeps it.
    public var lockedOutFingerprint: String?

    public init(
        lastAttempt: Date? = nil,
        consecutiveFailures: Int = 0,
        circuitOpenedAt: Date? = nil,
        lockedOutReason: String? = nil,
        lockedOutFingerprint: String? = nil
    ) {
        self.lastAttempt = lastAttempt
        self.consecutiveFailures = consecutiveFailures
        self.circuitOpenedAt = circuitOpenedAt
        self.lockedOutReason = lockedOutReason
        self.lockedOutFingerprint = lockedOutFingerprint
    }
}

public protocol SafetyStateStore {
    func load() -> RefreshSafetyState
    func save(_ state: RefreshSafetyState)
}

/// Persists safety state to disk, **without making disk success a precondition for
/// safety**.
///
/// The state is authoritative in memory. Disk is best-effort on top: it exists so
/// the protections survive a crash or a launchd restart, not so that a failed write
/// can quietly switch them off.
///
/// The previous version reloaded the file on every refresh. A failed `try?` write —
/// permissions, disk pressure, a missing directory — meant the next load returned
/// defaults, erasing `lastAttempt`, the failure count, the ten-minute floor and the
/// breaker. It failed open, which is the one thing a safety mechanism must not do.
public final class FileSafetyStateStore: SafetyStateStore {
    private let url: URL
    private let lock = NSLock()
    private var state: RefreshSafetyState
    private(set) public var lastPersistError: String?

    public init(url: URL? = nil) {
        if let url {
            self.url = url
        } else {
            let directory = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("claude-usage-bar", isDirectory: true)
            SecureStore.prepareDirectory(directory)
            self.url = directory.appendingPathComponent("refresh-safety.json")
        }
        self.state = Self.readFromDisk(self.url) ?? RefreshSafetyState()
    }

    public func load() -> RefreshSafetyState {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    public func save(_ newState: RefreshSafetyState) {
        lock.lock()
        state = newState
        lock.unlock()

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(newState)
            try SecureStore.write(data, to: url)
            lock.lock(); lastPersistError = nil; lock.unlock()
        } catch {
            // Surfaced, not swallowed — but the in-memory state above still stands,
            // so the throttle and breaker keep working for this process.
            lock.lock(); lastPersistError = error.localizedDescription; lock.unlock()
            Log.write("safety: could not persist state — \(error.localizedDescription) (in-process protection still active)")
        }
    }

    private static func readFromDisk(_ url: URL) -> RefreshSafetyState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(RefreshSafetyState.self, from: data)
    }
}
