import Combine
import Foundation

enum FetchOutcome {
    case success(Usage)
    case rateLimited(retryAfter: TimeInterval)
    case auth(AuthProblem)
    case noCredentials
    case error(String)
}

/// Fetches usage, renewing the access token through `TokenRefresher` when it expires.
///
/// Credentials come from `CredentialAuthority` and nowhere else. This type never
/// reads storage directly and never reconstructs a credential — the authority holds
/// the snapshot, a refresh returns the next one, and that is the whole lifecycle.
final class UsageFetcher {
    static let defaultEndpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let fallbackBackoff: TimeInterval = 300

    private let authority: CredentialAuthority
    private let refresher: TokenRefresher
    private let transport: HTTPTransport
    private let clock: Clock
    private let endpoint: URL

    init(
        authority: CredentialAuthority,
        refresher: TokenRefresher,
        transport: HTTPTransport,
        clock: Clock = SystemClock(),
        endpoint: URL = UsageFetcher.defaultEndpoint
    ) {
        self.authority = authority
        self.refresher = refresher
        self.transport = transport
        self.clock = clock
        self.endpoint = endpoint
    }

    func fetch(completion: @escaping (FetchOutcome) -> Void) {
        let snapshot: CredentialSnapshot
        do {
            snapshot = try authority.current()
        } catch {
            Log.write("fetch: no credentials — \(error)")
            completion(.noCredentials)
            return
        }

        if snapshot.credentials.isExpired(at: clock.now) {
            Log.write("fetch: token expired, renewing")
            renewThenSend(completion: completion)
            return
        }

        send(snapshot, allowRenew: true, completion: completion)
    }

    private func renewThenSend(completion: @escaping (FetchOutcome) -> Void) {
        refresher.refresh { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let renewed):
                guard !renewed.credentials.isExpired(at: self.clock.now) else {
                    // Succeeded but produced something unusable — clock skew, or a
                    // response we are misreading. Count it against the breaker
                    // rather than looping.
                    self.refresher.noteIneffective()
                    completion(.auth(.circuitOpen(retryAt: nil)))
                    return
                }
                self.send(renewed, allowRenew: false, completion: completion)

            case .failure(let error):
                Log.write("fetch: renewal failed — \(error.summary)")
                completion(.auth(Self.problem(from: error, now: self.clock.now)))
            }
        }
    }

    /// Maps a refresh failure to the state the user sees. Each keeps its own remedy;
    /// none of them becomes a generic "run claude".
    private static func problem(from error: RefreshError, now: Date) -> AuthProblem {
        switch error {
        case .throttled(let retryIn): return .refreshThrottled(until: now.addingTimeInterval(retryIn))
        case .circuitOpen(let retryAt): return .circuitOpen(retryAt: retryAt)
        case .rejected: return .rejected
        case .noRefreshToken: return .noRefreshToken
        case .rotationNotPersisted(let why): return .rotationNotPersisted(why)
        case .storageWriteFailed(let why): return .keychainWriteFailed(why)
        case .server(let status): return .serviceUnavailable("HTTP \(status)")
        case .transport(let why): return .serviceUnavailable(why)
        case .malformedResponse: return .serviceUnavailable("malformed response")
        }
    }

    private func send(_ snapshot: CredentialSnapshot, allowRenew: Bool, completion: @escaping (FetchOutcome) -> Void) {
        var request = URLRequest(url: endpoint)
        request.setValue("Bearer \(snapshot.credentials.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15

        transport.send(request) { [weak self] result in
            guard let self else { return }

            switch result {
            case .failure(let error):
                Log.write("fetch: transport error — \(error.localizedDescription)")
                completion(.error(error.localizedDescription))

            case .success(let reply):
                switch reply.status {
                case 200:
                    guard let usage = Self.parse(reply.body, plan: snapshot.credentials.subscriptionType) else {
                        Log.write("fetch: unexpected response shape")
                        completion(.error("Unexpected response shape"))
                        return
                    }
                    completion(.success(usage))

                case 429:
                    let advertised = reply.header("Retry-After").flatMap(TimeInterval.init)
                    let wait = advertised ?? Self.fallbackBackoff
                    Log.write("fetch: rate limited, backing off \(Int(wait))s")
                    completion(.rateLimited(retryAfter: wait))

                case 401, 403:
                    guard allowRenew else {
                        Log.write("fetch: \(reply.status) after renewal — giving up this round")
                        completion(.auth(.rejected))
                        return
                    }
                    // We believed this token was good and the server disagrees, so
                    // the CLI may have rotated it. One in-process reconcile — never a
                    // spawned `security` process — then renew if that turns up
                    // nothing newer.
                    Log.write("fetch: \(reply.status) on a token we held, reconciling with storage")
                    // Adopt only a *demonstrably different* credential. `try?` flattens
                    // here, so an unchanged read, a stale cached read, and an
                    // unreadable one all yield nil — and all three mean the same
                    // thing: we have nothing we can prove is current.
                    //
                    // In that case we must NOT refresh. Whoever replaced our
                    // credential may already have consumed the refresh token we are
                    // still holding, and replaying a consumed refresh token is the
                    // canonical signature of a stolen one — a server is entitled to
                    // answer it by revoking the entire family.
                    if let fresher = try? self.authority.reconcileWithStorage() {
                        Log.write("fetch: storage held a newer credential, retrying with it")
                        self.send(fresher, allowRenew: false, completion: completion)
                    } else {
                        Log.write("fetch: rejected credential and nothing newer in storage — refusing to renew")
                        completion(.auth(.supersededExternally))
                    }

                default:
                    Log.write("fetch: HTTP \(reply.status)")
                    completion(.error("HTTP \(reply.status)"))
                }
            }
        }
    }

    /// Parsed by hand rather than via Codable: the wire format is snake_case and
    /// American-spelled, and carries a long tail of keys we have no use for.
    ///
    /// These are already percentages (0–100). The CLI's statusline payload holds a
    /// fraction and multiplies — different layer, different unit.
    static func parse(_ data: Data, plan: String?) -> Usage? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        func window(_ key: String) -> UsageWindow? {
            guard
                let payload = root[key] as? [String: Any],
                let value = payload["utilization"] as? Double
            else { return nil }
            return UsageWindow(utilisation: value, resetsAt: (payload["resets_at"] as? String).flatMap(parseTimestamp))
        }

        let fiveHour = window("five_hour")
        let sevenDay = window("seven_day")
        guard fiveHour != nil || sevenDay != nil else { return nil }
        return Usage(fiveHour: fiveHour, sevenDay: sevenDay, plan: plan)
    }

    private static func parseTimestamp(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }
}

final class UsageModel: ObservableObject {
    @Published private(set) var state: UsageState = .loading

    /// The most recent good reading, whatever the current state is. The menu bar
    /// draws from this: a rate limit or a dropped request doesn't make a
    /// two-minute-old number wrong.
    private(set) var latest: Snapshot?

    private let fetcher: UsageFetcher
    private let refresher: TokenRefresher
    private let clock: Clock
    private let persistSnapshots: Bool
    private var notBefore: Date?
    private var lastAttempt: Date?

    private static let minimumInterval: TimeInterval = 30

    init(fetcher: UsageFetcher, refresher: TokenRefresher, clock: Clock = SystemClock(), persistSnapshots: Bool = true) {
        self.fetcher = fetcher
        self.refresher = refresher
        self.clock = clock
        self.persistSnapshots = persistSnapshots
        latest = persistSnapshots ? SnapshotCache.load() : nil
    }

    /// The wiring the app uses. Kept here so `main.swift` stays a shell.
    static func live() -> UsageModel {
        let authority = CredentialAuthority(storage: KeychainCredentialStorage())
        let transport = URLSessionTransport()
        let refresher = TokenRefresher(
            authority: authority,
            transport: transport,
            safety: FileSafetyStateStore()
        )
        let fetcher = UsageFetcher(authority: authority, refresher: refresher, transport: transport)
        return UsageModel(fetcher: fetcher, refresher: refresher)
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// What a refresh is for. These are two different things and conflating them was
    /// a defect: a user asking to retry renewal is not a user overruling the usage
    /// endpoint.
    enum Intent {
        case scheduled
        case userInitiated
    }

    /// `.userInitiated` is the documented recovery path for an open circuit — a
    /// person clicking Refresh closes the breaker.
    ///
    /// It deliberately does **not** clear `notBefore` or `lastAttempt`. Those belong
    /// to the *usage* endpoint: `notBefore` is that server's own `Retry-After`, and
    /// `lastAttempt` is the 30-second floor. An earlier version cleared both, so
    /// clicking Refresh during a 429 sent another request immediately and repeated
    /// clicking hammered a metered endpoint inside the exact window it had asked us
    /// to stay out of. Wanting the number sooner is not permission to ignore the
    /// server, and it cannot clear a lock-out either.
    func refresh(_ intent: Intent = .scheduled) {
        if intent == .userInitiated {
            refresher.resetCircuit()
        }

        let now = clock.now

        if let notBefore, now < notBefore {
            state = .rateLimited(until: notBefore, last: latest)
            return
        }
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < Self.minimumInterval {
            return
        }
        lastAttempt = now

        fetcher.fetch { [weak self] outcome in
            guard let self else { return }
            // Inline when already on the main thread, rather than always hopping.
            // The hop is invisible in production and made the model untestable
            // synchronously — the rate-limit guard could not be asserted at all.
            self.onMain {
                switch outcome {
                case .success(let usage):
                    let snapshot = Snapshot(usage: usage, at: self.clock.now)
                    self.notBefore = nil
                    self.latest = snapshot
                    if self.persistSnapshots { SnapshotCache.save(snapshot) }
                    self.state = .ok(snapshot)

                case .rateLimited(let retryAfter):
                    let until = self.clock.now.addingTimeInterval(retryAfter)
                    self.notBefore = until
                    self.state = .rateLimited(until: until, last: self.latest)

                case .auth(let problem):
                    self.state = .authProblem(problem, last: self.latest)

                case .noCredentials:
                    self.state = .noCredentials

                case .error(let message):
                    self.state = .failed(message, last: self.latest)
                }
            }
        }
    }
}
