import Foundation
import UsageBarDomain
import UsageBarProviders

public final class AntigravityLoopbackHTTPClient: AntigravityLoopbackClient, Sendable {
    /// Which scheme the client speaks to `127.0.0.1`.
    ///
    /// `agy` 1.5.32 (16 Dec 2026) serves its language server on one plain HTTP port. Versions up to 1.5.30 also opened
    /// an HTTPS port. Measured on 17 Dec: 1.5.22 answers the quota call over HTTPS on one port and over HTTP on the
    /// other, and 1.5.32 answers only over HTTP (`scratch/agy-plain-http-2026-12-17/probe/`). So the `agy` child Quota
    /// Finch starts gets `.http`, on every version. Antigravity.app's `language_server` and the editor's `--hub`
    /// server keep `.https`, on the port that discovery finds for each (measured 3 Dec, plan
    /// 2026-12-03-antigravity-editor-discovery-file.md).
    ///
    /// TLS here never proved who answered: `ScopedTLSDelegate` accepts any certificate for `127.0.0.1`. The one server
    /// check is that the port is a `127.0.0.1` listener owned by the expected pid. The CSRF token proves Quota Finch to
    /// the server, not the other way round. Plan 2026-12-17-agy-child-plain-http.md.
    public enum Scheme: String, Sendable {
        case https
        case http
    }

    public static let unleashPath = "/exa.language_server_pb.LanguageServerService/GetUnleashData"
    public static let quotaPath = "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary"
    static let fixedRequestBodyData: Data = {
        let body: [String: String] = [
            "ideName": "antigravity",
            "extensionName": "antigravity",
            "locale": "en",
            "ideVersion": "unknown"
        ]
        return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
    }()

    static let forcedRequestBodyData: Data = {
        let body: [String: Any] = [
            "ideName": "antigravity",
            "extensionName": "antigravity",
            "locale": "en",
            "ideVersion": "unknown",
            "forceRefresh": true
        ]
        return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
    }()

    internal static let maxForceRefreshAge: Duration = .seconds(10)

    typealias PostExecutor = @Sendable (
        _ port: Int,
        _ path: String,
        _ csrfToken: SecretString?,
        _ body: Data,
        _ onNetworkErrorCode: (@Sendable (Int) -> Void)?
    ) async throws -> (status: Int, contentType: String?, data: Data)

    private let postExecutor: PostExecutor

    /// The scheme the production executor uses. A client made with `init(postExecutor:)` builds no URL, so its value
    /// is not used.
    public let scheme: Scheme

    public init(scheme: Scheme) {
        self.scheme = scheme
        self.postExecutor = { port, path, csrfToken, body, onNetworkErrorCode in
            try await Self.performProductionPost(
                scheme: scheme,
                port: port,
                path: path,
                csrfToken: csrfToken,
                body: body,
                onNetworkErrorCode: onNetworkErrorCode
            )
        }
    }

    internal init(postExecutor: @escaping PostExecutor) {
        self.scheme = .https
        self.postExecutor = postExecutor
    }

    public func probeGetUnleashData(port: Int, csrfToken: SecretString?) async throws -> Bool {
        let (status, _, _) = try await postExecutor(
            port,
            AntigravityLoopbackHTTPClient.unleashPath,
            csrfToken,
            AntigravityLoopbackHTTPClient.fixedRequestBodyData,
            nil
        )
        return status == 200
    }

    public func retrieveUserQuotaSummary(port: Int, csrfToken: SecretString?) async throws -> Data {
        try await retrieveUserQuotaSummary(
            port: port,
            csrfToken: csrfToken,
            onNetworkErrorCode: nil,
            onHTTPStatus: nil
        )
    }

    public func retrieveUserQuotaSummary(
        port: Int,
        csrfToken: SecretString?,
        onNetworkErrorCode: (@Sendable (Int) -> Void)?
    ) async throws -> Data {
        try await retrieveUserQuotaSummary(
            port: port,
            csrfToken: csrfToken,
            onNetworkErrorCode: onNetworkErrorCode,
            onHTTPStatus: nil
        )
    }

    public func retrieveUserQuotaSummary(
        port: Int,
        csrfToken: SecretString?,
        onNetworkErrorCode: (@Sendable (Int) -> Void)?,
        onHTTPStatus: (@Sendable (Int) -> Void)?
    ) async throws -> Data {
        let (status, contentType, data) = try await postExecutor(
            port,
            AntigravityLoopbackHTTPClient.quotaPath,
            csrfToken,
            AntigravityLoopbackHTTPClient.fixedRequestBodyData,
            onNetworkErrorCode
        )

        return try validateQuotaResponse(
            status: status,
            contentType: contentType,
            data: data,
            onHTTPStatus: onHTTPStatus
        )
    }

    public func refreshUserQuotaSummary(
        port: Int,
        csrfToken: SecretString?
    ) async throws -> Data? {
        let (status, contentType, data) = try await postExecutor(
            port,
            AntigravityLoopbackHTTPClient.quotaPath,
            csrfToken,
            AntigravityLoopbackHTTPClient.forcedRequestBodyData,
            nil
        )

        return try validateQuotaResponse(
            status: status,
            contentType: contentType,
            data: data,
            onHTTPStatus: nil
        )
    }

    private func validateQuotaResponse(
        status: Int,
        contentType: String?,
        data: Data,
        onHTTPStatus: (@Sendable (Int) -> Void)? = nil
    ) throws -> Data {
        guard (100...599).contains(status) else {
            throw ReadFailure.transport("Antigravity quota request returned invalid HTTP status")
        }

        onHTTPStatus?(status)

        guard status == 200 else {
            throw ReadFailure.transport("Antigravity quota request returned HTTP \(status)")
        }

        guard AntigravityLoopbackHTTPClient.isValidJSONContentType(contentType) else {
            throw ReadFailure.invalidPayload("Antigravity response Content-Type must be application/json")
        }

        guard let jsonObject = try? JSONSerialization.jsonObject(with: data, options: []) else {
            throw ReadFailure.invalidPayload("Antigravity response was not valid JSON")
        }

        try AntigravityLoopbackHTTPClient.validateJSONDepth(jsonObject)

        return data
    }

    // MARK: - Core POST Execution

    static func makeRequest(
        scheme: Scheme,
        port: Int,
        path: String,
        csrfToken: SecretString?,
        body: Data
    ) throws -> URLRequest {
        guard port >= 1 && port <= 65535 else {
            throw ReadFailure.transport("Antigravity port out of range")
        }

        guard let url = URL(string: "\(scheme.rawValue)://127.0.0.1:\(port)\(path)") else {
            throw ReadFailure.transport("Invalid loopback URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        if let csrfToken {
            request.setValue(csrfToken.reveal(), forHTTPHeaderField: "X-Codeium-Csrf-Token")
        }
        request.httpBody = body
        return request
    }

    static func makeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 3.0
        config.timeoutIntervalForResource = 3.0
        // No system or PAC proxy may carry a loopback request: over plain HTTP it would see the CSRF token and could
        // answer for the child. Over HTTPS it could only tunnel. Plan 2026-12-17-agy-child-plain-http.md, review A1.
        config.connectionProxyDictionary = [:]
        return config
    }

    private static func performProductionPost(
        scheme: Scheme,
        port: Int,
        path: String,
        csrfToken: SecretString?,
        body: Data,
        onNetworkErrorCode: (@Sendable (Int) -> Void)? = nil
    ) async throws -> (status: Int, contentType: String?, data: Data) {
        let request = try makeRequest(scheme: scheme, port: port, path: path, csrfToken: csrfToken, body: body)

        let config = makeSessionConfiguration()

        let taskHolder = TaskHolder()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = ScopedTLSDelegate(
                    expectedPort: port,
                    expectedPath: path,
                    isCallerCancelled: { taskHolder.wasCancelled },
                    onNetworkErrorCode: onNetworkErrorCode
                ) { result in
                    continuation.resume(with: result.map { resp, data in
                        (status: resp.statusCode, contentType: resp.value(forHTTPHeaderField: "Content-Type"), data: data)
                    })
                }

                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                let task = session.dataTask(with: request)
                taskHolder.set(session: session, task: task)
            }
        } onCancel: {
            taskHolder.cancel()
        }
    }

    // MARK: - Validation Helpers

    public static func isValidJSONContentType(_ contentType: String?) -> Bool {
        guard let contentType = contentType?.lowercased().trimmingCharacters(in: .whitespaces) else {
            return false
        }
        let parts = contentType.split(separator: ";")
        guard let mediaType = parts.first?.trimmingCharacters(in: .whitespaces) else {
            return false
        }
        return mediaType == "application/json"
    }

    public static func validateJSONDepth(_ object: Any, currentDepth: Int = 1, maxDepth: Int = 10) throws {
        guard currentDepth <= maxDepth else {
            throw ReadFailure.invalidPayload("Antigravity response exceeded maximum JSON nesting depth")
        }
        if let dict = object as? [String: Any] {
            for value in dict.values {
                try validateJSONDepth(value, currentDepth: currentDepth + 1, maxDepth: maxDepth)
            }
        } else if let array = object as? [Any] {
            for item in array {
                try validateJSONDepth(item, currentDepth: currentDepth + 1, maxDepth: maxDepth)
            }
        }
    }
}

final class TaskHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionTask?
    private var isCancelled = false

    func set(session: URLSession, task: URLSessionTask) {
        lock.lock()
        if isCancelled {
            lock.unlock()
            task.cancel()
            session.invalidateAndCancel()
            return
        }
        self.session = session
        self.task = task
        lock.unlock()
        task.resume()
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let s = self.session
        let t = self.task
        lock.unlock()
        t?.cancel()
        s?.invalidateAndCancel()
    }

    var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isCancelled
    }
}

/// Also carries the plain-HTTP requests to Quota Finch's own `agy` child, where no trust challenge arrives. Its size
/// cap, redirect refusal and error-code report apply to both schemes.
final class ScopedTLSDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let expectedHost = "127.0.0.1"
    let expectedPort: Int
    let expectedPath: String
    let expectedMethod = "POST"
    let maxBytes = 1024 * 1024 // 1 MiB

    private let lock = NSLock()
    private var receivedData = Data()
    private var response: HTTPURLResponse?
    private var completion: ((Result<(HTTPURLResponse, Data), Error>) -> Void)?
    private var exceededLimit = false
    private let isCallerCancelled: () -> Bool
    private var onNetworkErrorCode: (@Sendable (Int) -> Void)?

    init(
        expectedPort: Int,
        expectedPath: String,
        isCallerCancelled: @escaping () -> Bool = { false },
        onNetworkErrorCode: (@Sendable (Int) -> Void)? = nil,
        completion: @escaping (Result<(HTTPURLResponse, Data), Error>) -> Void
    ) {
        self.expectedPort = expectedPort
        self.expectedPath = expectedPath
        self.isCallerCancelled = isCallerCancelled
        self.onNetworkErrorCode = onNetworkErrorCode
        self.completion = completion
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.protocol == "https",
              let serverTrust = challenge.protectionSpace.serverTrust,
              challenge.protectionSpace.host == expectedHost,
              challenge.protectionSpace.port == expectedPort,
              !challenge.protectionSpace.isProxy() else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        guard let request = task.currentRequest ?? task.originalRequest,
              let url = request.url,
              url.scheme == "https",
              url.host == expectedHost,
              url.port == expectedPort,
              url.path == expectedPath,
              url.query == nil,
              url.fragment == nil,
              url.user == nil,
              url.password == nil,
              request.httpMethod == expectedMethod else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        completionHandler(.useCredential, URLCredential(trust: serverTrust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        lock.lock()
        self.response = http
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        defer { lock.unlock() }
        if receivedData.count + data.count > maxBytes {
            exceededLimit = true
            dataTask.cancel()
        } else {
            receivedData.append(data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let comp = self.completion
        self.completion = nil
        var callback = self.onNetworkErrorCode
        self.onNetworkErrorCode = nil
        let over = self.exceededLimit
        let resp = self.response
        let data = self.receivedData
        lock.unlock()

        session.invalidateAndCancel()

        guard let comp else { return }

        // Caller/parent cancellation strictly takes precedence over limit and transport errors
        if isCallerCancelled() {
            callback = nil
            comp(.failure(CancellationError()))
            return
        }

        if let error {
            let nsError = error as NSError
            if nsError.code == NSURLErrorCancelled && over {
                callback = nil
                comp(.failure(ReadFailure.invalidPayload("Antigravity response exceeded 1 MiB limit")))
            } else if nsError.code == NSURLErrorTimedOut {
                if nsError.domain == NSURLErrorDomain {
                    callback?(nsError.code)
                }
                callback = nil
                comp(.failure(ReadFailure.transport("Antigravity request timed out")))
            } else {
                if nsError.domain == NSURLErrorDomain {
                    callback?(nsError.code)
                }
                callback = nil
                comp(.failure(ReadFailure.transport("Antigravity loopback connection failed")))
            }
            return
        }

        callback = nil

        if over {
            comp(.failure(ReadFailure.invalidPayload("Antigravity response exceeded 1 MiB limit")))
            return
        }

        guard let http = resp else {
            comp(.failure(ReadFailure.transport("Antigravity loopback response was not HTTP")))
            return
        }

        comp(.success((http, data)))
    }
}

extension AntigravityLoopbackClient {
    /// Decision rule for fresh Antigravity quota numbers via forceRefresh.
    ///
    /// At 20:05:18 on 23 Sep 2026 the Gemini 5-hour window reset. Quota Finch showed "Resetting…"
    /// for over 6 minutes while the CLI showed 100%, because RetrieveUserQuotaSummary returns
    /// a language-server cached copy refreshed roughly every 5 minutes.
    ///
    /// Measurements on 23 Sep 2026 (Quota Finch child):
    /// - Cached request: 11 ms (copy stamped 3 minutes prior).
    /// - Forced request ("forceRefresh": true): 792 ms (stamped at request, 3.2 points lower).
    /// - Over six forced requests: 395 to 1,455 ms against 3.0 s loopback timeout.
    ///
    /// Background polls (.scheduled) are not forced unless a window has passed its reset, avoiding unnecessary ~1s latency and work.
    /// If a forced request fails for any reason other than cancellation, the failure is logged as a diagnostic line
    /// and the read ends with `AntigravityForcedRefreshFailure`, unless the server was started in this read, which
    /// keeps its cached reading. A fresh server still ends the read when its cached reading holds an untouched window and
    /// the forced answer is rejected as an invalid or unsupported payload, before or during decoding (25 Nov 2026, see
    /// the `catch` below). Until 4 Oct 2026 every forced failure kept the cached reading; after a sleep, that
    /// showed copies up to 16 h old as live (plan 2026-10-04-antigravity-wake-held-copy.md).
    ///
    /// Read age is measured using `ContinuousClock` (monotonic), not wall clock, so mid-read
    /// wall clock adjustments cannot disguise an old read as young. If the read has already
    /// taken >= 10 seconds, forcing is skipped to preserve the coordinator's 20s budget and the
    /// 15s discovery timeout.
    internal func applyForcedRefreshIfNeeded(
        cachedReading: ProviderReading,
        serverStartedThisRead: Bool,
        port: Int,
        csrfToken: SecretString?,
        intent: Intent,
        now: Date,
        startedAt: ContinuousClock.Instant,
        contradictedBy contradiction: ReadFailure? = nil,
        onDiagnostic: (String) -> Void,
        revalidate: (@Sendable () throws -> Bool)? = nil
    ) async throws -> ProviderReading {
        let shouldForce: Bool
        switch intent {
        case .userInitiated, .wake:
            shouldForce = true
        case .scheduled:
            // An untouched window has no reset, so it never passes one. First use shows when the server next
            // refreshes its own copy, or on a Refresh press or a wake. A copy an earlier forced answer contradicted
            // (`contradiction`) is never served unforced.
            shouldForce = contradiction != nil || cachedReading.windows.contains { $0.resetsAt.map { $0 <= now } ?? false }
        }

        guard shouldForce else {
            return cachedReading
        }

        // Revalidate before the age check so the age check still runs last before the POST, and outside the
        // forced `do` block below (Codex N2) so a pre-POST server change stays a plain ReadFailure (letting
        // AntigravityUsageReader fall through to the owned child) instead of AntigravityForcedRefreshFailure.
        if let revalidate {
            let stillValid: Bool
            do {
                stillValid = try revalidate()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ReadFailure.transport("Antigravity process inspection failed")
            }
            guard stillValid else {
                throw ReadFailure.transport("Antigravity server changed before forced read")
            }
        }

        // With a contradiction, the cached copy is not a fallback: a read that cannot force fails with the rejection.
        func fallBackToCache(_ why: String) throws -> ProviderReading {
            guard let contradiction else { return cachedReading }
            onDiagnostic("Antigravity forced refresh on port \(port) \(why); an earlier forced answer contradicted the cached untouched window, so the read fails")
            throw AntigravityForcedRefreshFailure(failure: contradiction, replayedHeldRejection: true)
        }

        guard ContinuousClock.now - startedAt < AntigravityLoopbackHTTPClient.maxForceRefreshAge else {
            onDiagnostic("Antigravity forced refresh on port \(port) skipped: read age exceeded \(AntigravityLoopbackHTTPClient.maxForceRefreshAge.components.seconds)s")
            return try fallBackToCache("was skipped")
        }

        do {
            guard let forcedData = try await refreshUserQuotaSummary(port: port, csrfToken: csrfToken) else {
                try Task.checkCancellation()
                return try fallBackToCache("returned no body")
            }
            try Task.checkCancellation()
            let forcedReading = try AntigravityQuotaDecoder.decode(forcedData)
            return forcedReading
        } catch is CancellationError {
            throw CancellationError()
        } catch let forced as AntigravityForcedRefreshFailure {
            // Thrown by `fallBackToCache` inside the `do`. It already carries the held rejection, so it passes through
            // rather than become a transport failure below (Codex second re-review, 25 Nov 2026).
            throw forced
        } catch {
            try Task.checkCancellation()
            // A read forces because it wants numbers newer than the server's held copy, and that copy can date from
            // before the Mac slept: on 1 Oct a wake read showed a copy 15.9 h old as live after its forced request
            // timed out (plan 2026-10-04-antigravity-wake-held-copy.md). So the read ends here. A server started in
            // this read keeps its copy: it did not exist before the read, and offline, fresh children were seen
            // answering HTTP 500 rather than a stored copy.
            //
            // One exception for a fresh server (Codex P1, 25 Nov 2026): its cached copy holds an untouched window and
            // the forced answer was rejected as a payload, invalid or unsupported. That includes a body the client
            // rejected before decoding, such as a wrong content type. A rejected newer answer may say the untouched
            // window is in use, so the cached 0% is no longer safe to publish, and the read ends. Every other forced
            // failure on a fresh server keeps today's fallback.
            let payloadFailed: Bool
            switch error as? ReadFailure {
            case .invalidPayload?, .unsupportedPayload?: payloadFailed = true
            default: payloadFailed = false
            }
            let rejectedBesideUntouchedCache = serverStartedThisRead && payloadFailed
                && cachedReading.windows.contains { $0.resetsAt == nil }
            let endsRead = !serverStartedThisRead || rejectedBesideUntouchedCache
            let outcome: String
            if rejectedBesideUntouchedCache {
                outcome = "the cached reading has an untouched window, so the read fails"
            } else {
                outcome = endsRead ? "the read fails" : "keeping the cached reading"
            }
            onDiagnostic("Antigravity forced refresh on port \(port) failed: \(error); \(outcome)")
            guard endsRead else { return cachedReading }
            throw AntigravityForcedRefreshFailure(
                failure: (error as? ReadFailure) ?? .transport("Antigravity forced refresh failed: \(error)"))
        }
    }
}

