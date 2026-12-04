import Foundation
import UsageBarDomain
import UsageBarProviders

public final class ClaudeUsageHTTPClient: NSObject, ClaudeUsageTransport, @unchecked Sendable {
    public static let defaultEndpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    public static let maxResponseBodyBytes = 65536 // 64 KB
    public static let maxJSONDepth = 10

    internal static let routePolicy = HTTPRoutePolicy(
        scheme: "https",
        host: "api.anthropic.com",
        allowedPorts: [443],
        path: "/api/oauth/usage",
        requireExactCanonicalString: nil
    )

    public let endpoint: URL
    public let clock: any WallClock
    public let session: URLSession
    private let onAccumulatedBytes: (@Sendable (Int) -> Void)?

    public init(
        endpoint: URL = ClaudeUsageHTTPClient.defaultEndpoint,
        clock: any WallClock = SystemWallClock(),
        customSession: URLSession? = nil,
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
        super.init()
    }

    public func getUsage(bearer: SecretString) async throws -> ClaudeUsageResponse {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(bearer.reveal())", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        guard let requestURL = request.url else {
            throw ReadFailure.transport("Missing request URL")
        }
        try ClaudeUsageHTTPClient.validateURL(requestURL)

        guard let requestMethod = request.httpMethod else {
            throw ReadFailure.transport("Missing request HTTP method")
        }
        try ClaudeUsageHTTPClient.validateMethod(requestMethod)

        let (data, response) = try await UsageHTTPTransportMechanics.loadData(
            session: session,
            request: request,
            maxBytes: ClaudeUsageHTTPClient.maxResponseBodyBytes,
            onAccumulatedBytes: onAccumulatedBytes
        )

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ReadFailure.transport("Response is not HTTPURLResponse")
        }

        let retryAfter = ClaudeUsageHTTPClient.parseRetryAfter(httpResponse: httpResponse, now: clock.now)

        if httpResponse.statusCode == 200 {
            try ClaudeUsageHTTPClient.validateJSONDepth(data: data, maxDepth: ClaudeUsageHTTPClient.maxJSONDepth)
        }

        return ClaudeUsageResponse(
            status: httpResponse.statusCode,
            body: data,
            retryAfter: retryAfter
        )
    }

    public static func validateURL(_ url: URL) throws {
        try UsageHTTPTransportMechanics.validateURL(url, against: routePolicy)
    }

    public static func validateMethod(_ method: String) throws {
        try UsageHTTPTransportMechanics.validateMethod(method, expected: "GET")
    }

    public static func parseRetryAfter(httpResponse: HTTPURLResponse, now: Date) -> Date? {
        UsageHTTPTransportMechanics.parseRetryAfter(httpResponse: httpResponse, now: now, maxDeltaSeconds: nil, allowPastDates: true)
    }

    public static func validateJSONDepth(data: Data, maxDepth: Int) throws {
        try UsageHTTPTransportMechanics.validateJSONDepth(data: data, maxDepth: maxDepth)
    }
}
