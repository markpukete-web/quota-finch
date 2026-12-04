import Foundation
import UsageBarDomain

final class RedirectBlockerDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // Refuse redirects: do not follow
        completionHandler(nil)
    }
}

public struct HTTPRoutePolicy: Sendable {
    public let scheme: String
    public let host: String
    public let allowedPorts: Set<Int>?
    public let path: String
    public let query: String?
    public let requireExactCanonicalString: String?

    public init(
        scheme: String,
        host: String,
        allowedPorts: Set<Int>?,
        path: String,
        query: String? = nil,
        requireExactCanonicalString: String?
    ) {
        self.scheme = scheme
        self.host = host
        self.allowedPorts = allowedPorts
        self.path = path
        self.query = query
        self.requireExactCanonicalString = requireExactCanonicalString
    }
}

private final class TransportTaskHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var isCancelled = false

    func setTask(_ task: URLSessionDataTask) {
        lock.lock()
        defer { lock.unlock() }
        if isCancelled {
            task.cancel()
        } else {
            self.task = task
        }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        isCancelled = true
        task?.cancel()
    }
}

final class StreamingBodyTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let onAccumulatedBytes: (@Sendable (Int) -> Void)?
    private var response: URLResponse?
    private var data = Data()
    private var completion: (@Sendable (Result<(Data, URLResponse), Error>) -> Void)?
    private var errorToPropagate: Error?

    init(
        maxBytes: Int,
        onAccumulatedBytes: (@Sendable (Int) -> Void)?,
        completion: (@Sendable (Result<(Data, URLResponse), Error>) -> Void)?
    ) {
        self.maxBytes = maxBytes
        self.onAccumulatedBytes = onAccumulatedBytes
        self.completion = completion
        super.init()
    }

    func setCompletion(_ completion: @escaping @Sendable (Result<(Data, URLResponse), Error>) -> Void) {
        self.completion = completion
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        self.response = response
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        self.response = response
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive chunk: Data
    ) {
        // Check prospective total before append; cancel upstream if cap is crossed
        if data.count + chunk.count >= maxBytes {
            errorToPropagate = ReadFailure.invalidPayload(UsageHTTPTransportMechanics.bodyTooLargeDetail)
            dataTask.cancel()
            return
        }
        data.append(chunk)
        onAccumulatedBytes?(data.count)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let completion = self.completion else { return }
        self.completion = nil

        if let customError = errorToPropagate {
            completion(.failure(customError))
            return
        }

        if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                completion(.failure(CancellationError()))
            } else {
                completion(.failure(ReadFailure.transport(UsageHTTPTransportMechanics.transportDetail(for: nsError))))
            }
            return
        }

        guard let response = self.response else {
            completion(.failure(ReadFailure.transport(UsageHTTPTransportMechanics.missingResponseDetail)))
            return
        }

        completion(.success((data, response)))
    }
}

public enum UsageHTTPTransportMechanics {
    private static let knownErrorDomains: Set<String> = [
        NSURLErrorDomain,
        NSPOSIXErrorDomain,
        NSOSStatusErrorDomain,
        NSCocoaErrorDomain,
        kCFErrorDomainCFNetwork as String
    ]

    /// Formats a diagnostic transport detail from an NSError domain and code without exposing sensitive fields.
    static func transportDetail(for error: NSError) -> String {
        if error.domain == NSURLErrorDomain {
            let word: String
            switch error.code {
            case -1009:
                word = "offline"
            case -1001:
                word = "timed out"
            case -1003:
                word = "host not found"
            case -1004:
                word = "cannot connect"
            case -1005:
                word = "connection lost"
            case -1006:
                word = "DNS failed"
            case -1200:
                word = "TLS failed"
            default:
                word = "network error"
            }
            return "Network request failed: \(word) (\(error.code))"
        } else if knownErrorDomains.contains(error.domain) {
            return "Network request failed: \(error.domain) (\(error.code))"
        } else {
            return "Network request failed: unknown domain (\(error.code))"
        }
    }

    // The delegate's two fixed details, and the two loadDataFailureDetail(for:) gives for what is not a
    // ReadFailure. The Claude helper sends these across its process boundary, so the app must know the whole set.
    static let missingResponseDetail = "Missing HTTP response"
    public static let bodyTooLargeDetail = "Response body exceeded size limit"
    static let cancelledDetail = "Cancelled"
    static let unexpectedErrorDetail = "Unexpected error"

    /// The detail for an error thrown by `loadData`, for a caller that must report it outside this process.
    /// `ReadFailure.transport` carries a `transportDetail(for:)` string or `missingResponseDetail`, and
    /// `invalidPayload` carries `bodyTooLargeDetail`: the delegate throws only those. `CancellationError` follows a
    /// cancelled task; in the Claude helper this arm is defensive, since its top-level task is never cancelled and
    /// its deadline exits the process (`_exit(124)`). Anything else is not thrown today.
    public static func loadDataFailureDetail(for error: Error) -> String {
        switch error {
        case ReadFailure.transport(let detail), ReadFailure.invalidPayload(let detail):
            return detail
        case is CancellationError:
            return cancelledDetail
        default:
            return unexpectedErrorDetail
        }
    }

    /// True only for a detail `loadDataFailureDetail(for:)` gives for an error `loadData` throws. The Claude helper
    /// forwards it across its process boundary, which takes no free text (`ClaudeDesktopIPCTests.swift:236-247`), so
    /// the app accepts nothing else there. It formats the code again and compares, so the grammar lives only in
    /// `transportDetail(for:)`: "offline (-1001)", "(+5)" and trailing text all fail (plan
    /// 2026-10-02-claude-failure-detail.md, change 3).
    static func isLoadDataFailureDetail(_ detail: String) -> Bool {
        if [missingResponseDetail, bodyTooLargeDetail, cancelledDetail, unexpectedErrorDetail].contains(detail) {
            return true
        }
        guard detail.last == ")", let codeStart = detail.range(of: " (", options: .backwards),
              let code = Int(detail[codeStart.upperBound ..< detail.index(before: detail.endIndex)]) else {
            return false
        }
        // "UsageBar.unknown" is outside knownErrorDomains, so it rebuilds the "unknown domain" form.
        let domains = Array(knownErrorDomains) + ["UsageBar.unknown"]
        return domains.contains { transportDetail(for: NSError(domain: $0, code: code)) == detail }
    }

    public static func makeEphemeralSession(
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        return URLSession(configuration: config, delegate: RedirectBlockerDelegate(), delegateQueue: nil)
    }

    public static func loadData(
        session: URLSession,
        request: URLRequest,
        maxBytes: Int,
        onAccumulatedBytes: (@Sendable (Int) -> Void)?
    ) async throws -> (Data, URLResponse) {
        let holder = TransportTaskHolder()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = StreamingBodyTaskDelegate(
                    maxBytes: maxBytes,
                    onAccumulatedBytes: onAccumulatedBytes
                ) { result in
                    continuation.resume(with: result)
                }
                let dataTask = session.dataTask(with: request)
                dataTask.delegate = delegate
                holder.setTask(dataTask)
                dataTask.resume()
            }
        } onCancel: {
            holder.cancel()
        }
    }

    public static func validateURL(_ url: URL, against policy: HTTPRoutePolicy) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ReadFailure.transport("Invalid URL")
        }

        guard let scheme = components.scheme?.lowercased() else {
            throw ReadFailure.transport("Missing URL scheme")
        }
        guard scheme == policy.scheme.lowercased() else {
            throw ReadFailure.transport("Invalid URL scheme")
        }

        guard let host = components.host?.lowercased() else {
            throw ReadFailure.transport("Missing URL host")
        }
        guard host == policy.host.lowercased() else {
            throw ReadFailure.transport("Invalid URL host")
        }

        guard components.user == nil && components.password == nil else {
            throw ReadFailure.transport("URL must not contain user info")
        }

        if let allowedPorts = policy.allowedPorts {
            guard components.port == nil || allowedPorts.contains(components.port!) else {
                throw ReadFailure.transport("Invalid URL port")
            }
        } else {
            guard components.port == nil else {
                throw ReadFailure.transport("URL must not contain explicit port")
            }
        }

        let path = components.percentEncodedPath.isEmpty ? components.path : components.percentEncodedPath
        guard path == policy.path else {
            throw ReadFailure.transport("Invalid URL path")
        }

        guard components.query == policy.query else {
            throw ReadFailure.transport(policy.query == nil ? "URL must not contain query" : "Invalid URL query")
        }

        guard components.fragment == nil else {
            throw ReadFailure.transport("URL must not contain fragment")
        }

        if let canonical = policy.requireExactCanonicalString {
            guard url.absoluteString == canonical else {
                throw ReadFailure.transport("URL does not match canonical spelling")
            }
        }
    }

    public static func validateMethod(_ method: String, expected: String) throws {
        guard method.uppercased() == expected.uppercased() else {
            throw ReadFailure.transport("Invalid HTTP method")
        }
    }

    public static func parseRetryAfter(
        httpResponse: HTTPURLResponse,
        now: Date,
        maxDeltaSeconds: TimeInterval?,
        allowPastDates: Bool
    ) -> Date? {
        guard let rawValue = httpResponse.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.isEmpty else {
            return nil
        }

        // 1. Delta seconds
        if let seconds = Double(rawValue) {
            let minAllowed: Double = allowPastDates ? 0 : 0.000001
            guard seconds.isFinite, !seconds.isNaN, seconds >= minAllowed else {
                return nil
            }
            if let maxDelta = maxDeltaSeconds {
                guard seconds <= maxDelta else { return nil }
            }
            let date = now.addingTimeInterval(seconds)
            if !allowPastDates {
                guard date > now else { return nil }
            }
            return date
        }

        // 2. HTTP-Date (RFC 7231 / RFC 1123 / RFC 850 / asctime)
        let formatters: [DateFormatter] = [
            makeDateFormatter("EEE, dd MMM yyyy HH:mm:ss zzz"),
            makeDateFormatter("EEEE, dd-MMM-yy HH:mm:ss zzz"),
            makeDateFormatter("EEE MMM d HH:mm:ss yyyy")
        ]

        for formatter in formatters {
            if let date = formatter.date(from: rawValue) {
                if let maxDelta = maxDeltaSeconds {
                    guard date <= now.addingTimeInterval(maxDelta) else {
                        return nil
                    }
                }
                if !allowPastDates {
                    guard date > now else {
                        return nil
                    }
                }
                return date
            }
        }

        return nil
    }

    private static func makeDateFormatter(_ format: String) -> DateFormatter {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = format
        return df
    }

    // Exposed so the Claude Desktop helper can match depth failure explicitly.
    public static let jsonDepthExceededDetail = "JSON depth exceeds maximum"

    public static func validateJSONDepth(data: Data, maxDepth: Int) throws {
        guard let jsonObject = try? JSONSerialization.jsonObject(with: data) else {
            throw ReadFailure.invalidPayload("Invalid JSON data")
        }
        let depth = calculateDepth(jsonObject)
        if depth > maxDepth {
            throw ReadFailure.invalidPayload(jsonDepthExceededDetail)
        }
    }

    private static func calculateDepth(_ object: Any, currentDepth: Int = 1) -> Int {
        if let dict = object as? [String: Any] {
            var maxChild = currentDepth
            for value in dict.values {
                maxChild = max(maxChild, calculateDepth(value, currentDepth: currentDepth + 1))
            }
            return maxChild
        } else if let array = object as? [Any] {
            var maxChild = currentDepth
            for value in array {
                maxChild = max(maxChild, calculateDepth(value, currentDepth: currentDepth + 1))
            }
            return maxChild
        }
        return currentDepth
    }
}
