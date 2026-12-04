// Part of the old Claude-only UsageBarCore module. Quota Finch does not link that module
// (PackageStructureTests.testExecutableDoesNotDependOnUsageBarCoreDirectlyOrTransitively), and the app never renews
// a token: owning renewal caused POST-MORTEM failures 2, 4 and 5. The code stays because UsageFetcher and the
// UsageBarCoreTests still use it.

import CryptoKit
import Foundation

/// Why a refresh did not happen. Kept distinct all the way to the UI: a breaker, a
/// throttle, a keychain write failure and a genuine rejection have different
/// remedies, and collapsing them told the user something specific that was untrue.
public enum RefreshError: Error, Equatable {
    case noRefreshToken
    case throttled(retryIn: TimeInterval)
    case circuitOpen(retryAt: Date?)
    /// The token service rejected the refresh — re-authentication is genuinely needed.
    case rejected(status: Int)
    case server(status: Int)
    case malformedResponse
    /// Terminal. The server rotated our token but the new credential could not be
    /// stored, so the old one is presumed consumed and may never be replayed.
    case rotationNotPersisted(String)
    case storageWriteFailed(String)
    case transport(String)

    public var summary: String {
        switch self {
        case .noRefreshToken: return "no refresh token in the credential blob"
        case .throttled(let retryIn): return "throttled, \(Int(retryIn))s remaining"
        case .circuitOpen: return "circuit breaker open"
        case .rejected(let status): return "refresh rejected (\(status))"
        case .server(let status): return "token service error (\(status))"
        case .malformedResponse: return "malformed token response"
        case .rotationNotPersisted(let why): return "rotation could not be saved — \(why)"
        case .storageWriteFailed(let why): return "keychain write failed — \(why)"
        case .transport(let why): return "transport error — \(why)"
        }
    }
}

/// Renews the access token and writes it back to the shared keychain entry.
///
/// # Rules, each of which exists because breaking it caused an incident
///
///  1. **Start from the authority's in-memory snapshot, never from storage.**
///     Re-reading can return a stale blob and replay an already-rotated refresh
///     token — see `CredentialAuthority`.
///  2. **Never spawn a process to read credentials.** That produced the keychain
///     prompt storm.
///  3. **Merge into the existing blob**, so fields this app does not understand
///     survive.
///  4. **Write nothing on failure.**
///  5. **Throttle and break the circuit, with the state held in memory and
///     persisted**, so neither a crash nor a failed disk write can disable it.
///  6. **A rotation that cannot be persisted is terminal.** Once the server has
///     issued a replacement, the old token is presumed consumed; retrying it is the
///     precise behaviour the authoritative-snapshot design exists to prevent.
///
/// There are deliberately **no plaintext credential backups**. Ten complete blobs —
/// live refresh tokens — on disk were a worse exposure than the keychain they came
/// from, and were not even a working rollback: the server can rotate before the
/// local write commits, so restoring one can restore a consumed token.
public final class TokenRefresher {
    public static let defaultEndpoint = URL(string: "https://platform.claude.com/v1/oauth/token")!

    /// Claude Code's OAuth client, from the CLI binary's own `CLIENT_ID` constant.
    /// A public client, so this carries no secret.
    public static let defaultClientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"

    public static let defaultMinimumInterval: TimeInterval = 600
    public static let defaultFailureLimit = 3
    /// How long an open circuit waits before allowing exactly one trial. Without
    /// this, three failures during a transient outage disabled renewal permanently —
    /// and persisting the state meant restarting no longer helped.
    public static let defaultHalfOpenAfter: TimeInterval = 1800

    private let authority: CredentialAuthority
    private let transport: HTTPTransport
    private let clock: Clock
    private let safety: SafetyStateStore
    private let endpoint: URL
    private let clientID: String
    private let minimumInterval: TimeInterval
    private let failureLimit: Int
    private let halfOpenAfter: TimeInterval

    private let lock = NSLock()
    private var inFlight = false
    /// Fingerprint of the token most recently sent, so a lost rotation can record
    /// *which* credential became unsafe. Refreshes are serialised by `inFlight`, so
    /// one slot is enough.
    private var lastSentFingerprint: String?

    /// SHA-256, hex. Lets two credentials be compared without either being stored.
    public static func fingerprint(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public init(
        authority: CredentialAuthority,
        transport: HTTPTransport,
        clock: Clock = SystemClock(),
        safety: SafetyStateStore,
        endpoint: URL = TokenRefresher.defaultEndpoint,
        clientID: String = TokenRefresher.defaultClientID,
        minimumInterval: TimeInterval = TokenRefresher.defaultMinimumInterval,
        failureLimit: Int = TokenRefresher.defaultFailureLimit,
        halfOpenAfter: TimeInterval = TokenRefresher.defaultHalfOpenAfter
    ) {
        self.authority = authority
        self.transport = transport
        self.clock = clock
        self.safety = safety
        self.endpoint = endpoint
        self.clientID = clientID
        self.minimumInterval = minimumInterval
        self.failureLimit = failureLimit
        self.halfOpenAfter = halfOpenAfter
    }

    /// An explicit user-initiated retry. Clears the failure count and the open
    /// circuit but **not** a lock-out, and **not** the request floor — a person
    /// clicking a button is a reason to try again, not a reason to hammer, and can
    /// never make replaying a consumed token safe.
    public func resetCircuit() {
        lock.lock()
        var state = safety.load()
        guard state.lockedOutReason == nil else {
            lock.unlock()
            Log.write("refresh: retry refused — locked out, credential state is unrecoverable here")
            return
        }
        state.consecutiveFailures = 0
        state.circuitOpenedAt = nil
        safety.save(state)
        lock.unlock()
        Log.write("refresh: circuit reset by user")
    }

    public func refresh(completion: @escaping (Result<CredentialSnapshot, RefreshError>) -> Void) {
        lock.lock()
        if inFlight {
            lock.unlock()
            completion(.failure(.throttled(retryIn: 0)))
            return
        }

        var state = safety.load()

        // Rule 6 — terminal, and survives restarts by design.
        //
        // It is escapable by exactly one thing: the credential actually changing.
        // `claude auth login` is the remedy we print, and it cannot reach into this
        // file — so without this check the app stayed locked out permanently even
        // after the user had done precisely what it asked.
        if let reason = state.lockedOutReason {
            let currentFingerprint = (try? authority.current().credentials.refreshToken)
                .flatMap { $0 }
                .map(Self.fingerprint)

            // Fail closed: clear only when we can *prove* the stored credential is a
            // different one. An absent recorded fingerprint means we cannot prove it,
            // so the lock-out stands.
            if let recorded = state.lockedOutFingerprint,
               let currentFingerprint,
               currentFingerprint != recorded {
                state.lockedOutReason = nil
                state.lockedOutFingerprint = nil
                state.consecutiveFailures = 0
                state.circuitOpenedAt = nil
                safety.save(state)
                Log.write("refresh: lock-out cleared — the stored credential is no longer the one that became unsafe")
            } else {
                lock.unlock()
                completion(.failure(.rotationNotPersisted(reason)))
                return
            }
        }

        if state.consecutiveFailures >= failureLimit {
            let openedAt = state.circuitOpenedAt ?? clock.now
            if clock.now.timeIntervalSince(openedAt) >= halfOpenAfter {
                // Half-open: allow exactly one trial. Sitting one below the limit
                // means a single further failure re-opens it immediately.
                state.consecutiveFailures = failureLimit - 1
                state.circuitOpenedAt = nil
                safety.save(state)
                Log.write("refresh: circuit half-open, allowing one trial")
            } else {
                lock.unlock()
                let retryAt = openedAt.addingTimeInterval(halfOpenAfter)
                Log.write("refresh: BLOCKED — circuit open until \(retryAt)")
                completion(.failure(.circuitOpen(retryAt: retryAt)))
                return
            }
        }

        if let last = state.lastAttempt {
            let elapsed = clock.now.timeIntervalSince(last)
            if elapsed < minimumInterval {
                lock.unlock()
                let remaining = minimumInterval - elapsed
                Log.write("refresh: throttled, \(Int(remaining))s remaining")
                completion(.failure(.throttled(retryIn: remaining)))
                return
            }
        }

        inFlight = true
        state.lastAttempt = clock.now
        safety.save(state)
        lock.unlock()

        perform { [weak self] result in
            guard let self else { return }
            self.lock.lock()
            self.inFlight = false
            var updated = self.safety.load()
            switch result {
            case .success:
                updated.consecutiveFailures = 0
                updated.circuitOpenedAt = nil
            case .failure(let error):
                if case .rotationNotPersisted(let reason) = error {
                    updated.lockedOutReason = reason
                    updated.lockedOutFingerprint = self.lastSentFingerprint
                }
                updated.consecutiveFailures += 1
                if updated.consecutiveFailures >= self.failureLimit, updated.circuitOpenedAt == nil {
                    updated.circuitOpenedAt = self.clock.now
                }
            }
            self.safety.save(updated)
            self.lock.unlock()
            completion(result)
        }
    }

    /// Records a refresh that reported success but left the credential unusable.
    public func noteIneffective() {
        lock.lock()
        var state = safety.load()
        state.consecutiveFailures += 1
        if state.consecutiveFailures >= failureLimit, state.circuitOpenedAt == nil {
            state.circuitOpenedAt = clock.now
        }
        safety.save(state)
        lock.unlock()
        Log.write("refresh: reported success but credential still unusable")
    }

    private func perform(completion: @escaping (Result<CredentialSnapshot, RefreshError>) -> Void) {
        let snapshot: CredentialSnapshot
        do {
            snapshot = try authority.current()
        } catch {
            completion(.failure(.transport("could not read credentials: \(error)")))
            return
        }
        guard let refreshToken = snapshot.credentials.refreshToken else {
            completion(.failure(.noRefreshToken))
            return
        }
        lock.lock()
        lastSentFingerprint = Self.fingerprint(refreshToken)
        lock.unlock()

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.timeoutInterval = 20
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientID,
        ])

        transport.send(request) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                Log.write("refresh: transport error — \(error.localizedDescription)")
                completion(.failure(.transport(error.localizedDescription)))

            case .success(let reply):
                guard reply.status == 200 else {
                    Log.write("refresh: HTTP \(reply.status) — nothing written")
                    completion(.failure(
                        reply.status == 401 || reply.status == 403
                            ? .rejected(status: reply.status)
                            : .server(status: reply.status)
                    ))
                    return
                }
                completion(self.commit(reply.body, from: snapshot, sent: refreshToken))
            }
        }
    }

    private func commit(_ body: Data, from snapshot: CredentialSnapshot, sent: String) -> Result<CredentialSnapshot, RefreshError> {
        guard
            let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            let accessToken = payload["access_token"] as? String
        else { return .failure(.malformedResponse) }

        let returned = payload["refresh_token"] as? String
        let rotated = returned != nil && returned != sent
        let expiry = (payload["expires_in"] as? Double).map { clock.now.addingTimeInterval($0) }

        let next: CredentialSnapshot
        do {
            next = try snapshot.merging(accessToken: accessToken, refreshToken: returned, expiresAt: expiry)
        } catch {
            return .failure(.malformedResponse)
        }

        do {
            try authority.persist(next)
        } catch {
            let reason = (error as? CredentialsError).map { "\($0)" } ?? error.localizedDescription
            if rotated {
                // The server has replaced our refresh token and we could not record
                // the replacement. The old one is presumed consumed, so this is
                // terminal — not a retryable failure.
                Log.write("refresh: ROTATION NOT PERSISTED — \(reason). Locking out automatic renewal.")
                return .failure(.rotationNotPersisted(reason))
            }
            Log.write("refresh: keychain write failed — \(reason)")
            return .failure(.storageWriteFailed(reason))
        }

        Log.write("refresh: ok — rotated=\(rotated) validFor=\(expiry.map { Int($0.timeIntervalSince(clock.now)) } ?? -1)s")
        return .success(next)
    }
}
