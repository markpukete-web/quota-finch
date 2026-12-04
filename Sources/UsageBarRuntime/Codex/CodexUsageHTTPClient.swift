import Foundation
import UsageBarDomain
import UsageBarProviders

public final class CodexUsageHTTPClient: NSObject, CodexUsageTransport, @unchecked Sendable {
    public static let defaultEndpoint = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    public static let maxResponseBodyBytes = 65536 // 64 KB
    public static let maxJSONDepth = 10

    internal static let routePolicy = HTTPRoutePolicy(
        scheme: "https",
        host: "chatgpt.com",
        allowedPorts: nil,
        path: "/backend-api/wham/usage",
        requireExactCanonicalString: "https://chatgpt.com/backend-api/wham/usage"
    )

    public static let defaultResetCreditsEndpoint = URL(string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits")!
    internal static let resetCreditsRoutePolicy = HTTPRoutePolicy(
        scheme: "https",
        host: "chatgpt.com",
        allowedPorts: nil,
        path: "/backend-api/wham/rate-limit-reset-credits",
        requireExactCanonicalString: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits"
    )

    public let endpoint: URL
    public let clock: any WallClock
    public let session: URLSession
    public let resetCreditsSession: URLSession
    private let onAccumulatedBytes: (@Sendable (Int) -> Void)?

    /// Production initializer: endpoint is fixed to https://chatgpt.com/backend-api/wham/usage
    /// and cannot be overridden by callers.
    public init(clock: any WallClock = SystemWallClock()) {
        self.endpoint = CodexUsageHTTPClient.defaultEndpoint
        self.clock = clock
        self.onAccumulatedBytes = nil
        self.session = UsageHTTPTransportMechanics.makeEphemeralSession(
            requestTimeout: 15,
            resourceTimeout: 15
        )
        self.resetCreditsSession = UsageHTTPTransportMechanics.makeEphemeralSession(
            requestTimeout: 4,
            resourceTimeout: 4
        )
        super.init()
    }

    /// Internal / test initializer: allows injecting a custom session or endpoint for validation testing.
    init(
        endpoint: URL = CodexUsageHTTPClient.defaultEndpoint,
        clock: any WallClock = SystemWallClock(),
        customSession: URLSession? = nil,
        customResetCreditsSession: URLSession? = nil,
        onAccumulatedBytes: (@Sendable (Int) -> Void)? = nil
    ) {
        self.endpoint = endpoint
        self.clock = clock
        self.onAccumulatedBytes = onAccumulatedBytes

        if let customSession {
            self.session = customSession
        } else {
            self.session = UsageHTTPTransportMechanics.makeEphemeralSession(
                requestTimeout: 15,
                resourceTimeout: 15
            )
        }

        if let customResetCreditsSession {
            self.resetCreditsSession = customResetCreditsSession
        } else {
            self.resetCreditsSession = UsageHTTPTransportMechanics.makeEphemeralSession(
                requestTimeout: 4,
                resourceTimeout: 4
            )
        }
        super.init()
    }

    private func executeGET(
        url: URL,
        routePolicy: HTTPRoutePolicy,
        session: URLSession,
        bearer: SecretString,
        accountID: SecretString
    ) async throws -> CodexUsageResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(bearer.reveal())", forHTTPHeaderField: "Authorization")
        request.setValue(accountID.reveal(), forHTTPHeaderField: "ChatGPT-Account-Id")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Usage-bar", forHTTPHeaderField: "User-Agent")

        guard let requestURL = request.url else {
            throw ReadFailure.transport("Missing request URL")
        }
        try UsageHTTPTransportMechanics.validateURL(requestURL, against: routePolicy)

        guard let requestMethod = request.httpMethod else {
            throw ReadFailure.transport("Missing request HTTP method")
        }
        try CodexUsageHTTPClient.validateMethod(requestMethod)

        let (data, response) = try await UsageHTTPTransportMechanics.loadData(
            session: session,
            request: request,
            maxBytes: CodexUsageHTTPClient.maxResponseBodyBytes,
            onAccumulatedBytes: onAccumulatedBytes
        )

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ReadFailure.transport("Response is not HTTPURLResponse")
        }

        let retryAfter = CodexUsageHTTPClient.parseRetryAfter(httpResponse: httpResponse, now: clock.now)

        if httpResponse.statusCode == 200 {
            try CodexUsageHTTPClient.validateContentType(httpResponse: httpResponse)
            try CodexUsageHTTPClient.validateJSONDepth(data: data, maxDepth: CodexUsageHTTPClient.maxJSONDepth)
        }

        return CodexUsageResponse(
            status: httpResponse.statusCode,
            body: data,
            retryAfter: retryAfter
        )
    }

    public func getResetCredits(bearer: SecretString, accountID: SecretString) async throws -> CodexUsageResponse {
        try await executeGET(
            url: CodexUsageHTTPClient.defaultResetCreditsEndpoint,
            routePolicy: CodexUsageHTTPClient.resetCreditsRoutePolicy,
            session: resetCreditsSession,
            bearer: bearer,
            accountID: accountID
        )
    }

    public func getUsage(bearer: SecretString, accountID: SecretString) async throws -> CodexUsageResponse {
        try await executeGET(
            url: endpoint,
            routePolicy: CodexUsageHTTPClient.routePolicy,
            session: session,
            bearer: bearer,
            accountID: accountID
        )
    }

    public static func validateURL(_ url: URL) throws {
        try UsageHTTPTransportMechanics.validateURL(url, against: routePolicy)
    }

    public static func validateMethod(_ method: String) throws {
        try UsageHTTPTransportMechanics.validateMethod(method, expected: "GET")
    }

    public static func validateContentType(httpResponse: HTTPURLResponse) throws {
        guard let rawContentType = httpResponse.value(forHTTPHeaderField: "Content-Type") else {
            throw ReadFailure.transport("Missing Content-Type header")
        }
        let mediaType = rawContentType.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard mediaType == "application/json" else {
            throw ReadFailure.transport("Invalid Content-Type header")
        }
    }

    public static func parseRetryAfter(httpResponse: HTTPURLResponse, now: Date) -> Date? {
        UsageHTTPTransportMechanics.parseRetryAfter(httpResponse: httpResponse, now: now, maxDeltaSeconds: 604_800, allowPastDates: false)
    }

    public static func validateJSONDepth(data: Data, maxDepth: Int) throws {
        try UsageHTTPTransportMechanics.validateJSONDepth(data: data, maxDepth: maxDepth)
    }
}
