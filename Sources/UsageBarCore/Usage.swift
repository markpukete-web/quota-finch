import AppKit
import Foundation
import SwiftUI

struct UsageWindow: Codable {
    let utilisation: Double
    let resetsAt: Date?
}

struct Usage: Codable {
    let fiveHour: UsageWindow?
    let sevenDay: UsageWindow?
    let plan: String?

    /// The binding constraint — whichever window sits closest to its limit.
    ///
    /// The menu bar shows this one rather than always showing the 5-hour figure.
    /// A calm 5h number sitting next to a hot 7d number is exactly the reading
    /// that would let you walk into a wall.
    var headline: (label: String, window: UsageWindow)? {
        let present: [(String, UsageWindow)] = [("5h", fiveHour), ("7d", sevenDay)]
            .compactMap { label, window in window.map { (label, $0) } }
        return present.max { $0.1.utilisation < $1.1.utilisation }
    }
}

struct Snapshot: Codable {
    let usage: Usage
    let at: Date
}

/// Why authentication is not currently working.
///
/// Kept distinct all the way to the popover. The previous version collapsed every
/// one of these into "Token expired — 401 / Run claude in any terminal", which was
/// a precise instruction that was usually wrong: running `claude` does not clear a
/// circuit breaker, undo a throttle, or fix a failed keychain write.
enum AuthProblem: Equatable {
    case refreshThrottled(until: Date)
    case circuitOpen(retryAt: Date?)
    /// The token service rejected the refresh. Re-authentication genuinely needed.
    case rejected
    case keychainWriteFailed(String)
    case serviceUnavailable(String)
    case noRefreshToken
    /// Our credential was rejected and storage holds nothing demonstrably newer.
    /// Terminal by design: the held refresh token may already have been consumed by
    /// whoever replaced it, so it must not be sent to the token endpoint.
    case supersededExternally
    /// The server rotated our token and the replacement could not be stored.
    case rotationNotPersisted(String)

    /// Whether this needs the user to act, or resolves on its own.
    var isActionable: Bool {
        switch self {
        case .refreshThrottled, .serviceUnavailable: return false
        case .circuitOpen, .rejected, .keychainWriteFailed, .noRefreshToken,
             .supersededExternally, .rotationNotPersisted: return true
        }
    }

    var headline: String {
        switch self {
        case .refreshThrottled: return "Renewal backing off"
        case .circuitOpen: return "Renewal paused"
        case .rejected: return "Sign-in required"
        case .keychainWriteFailed: return "Couldn't save renewed token"
        case .serviceUnavailable: return "Token service unreachable"
        case .noRefreshToken: return "No refresh token stored"
        case .supersededExternally: return "Credential replaced elsewhere"
        case .rotationNotPersisted: return "Renewal stopped for safety"
        }
    }

    /// The remedy, which must match the actual fault.
    ///
    /// "Restart the agent" was previously offered for an open circuit — and was
    /// false, because the breaker state is persisted and a restart carries it over.
    var remedy: String {
        switch self {
        case .refreshThrottled(let until):
            return "Retrying in \(describeRemaining(until))."
        case .circuitOpen(let retryAt):
            if let retryAt {
                return "Paused after repeated failures. It tries again in \(describeRemaining(retryAt)), or click Refresh to retry now."
            }
            return "Paused after repeated failures. Click Refresh to retry now."
        case .rejected:
            return "Run claude auth login in a terminal."
        case .keychainWriteFailed(let why):
            return "The keychain refused the write (\(why)). Check its access settings, then click Refresh."
        case .serviceUnavailable:
            return "Nothing to do — it will retry on its own."
        case .noRefreshToken:
            return "Run claude auth login in a terminal."
        case .supersededExternally:
            return "Something else renewed your credential. Quit and reopen the agent to pick up the current one."
        case .rotationNotPersisted:
            return "A renewed token couldn't be saved, so renewal stopped rather than risk reusing a spent one. Run claude auth login in a terminal."
        }
    }
}

enum UsageState {
    case loading
    case ok(Snapshot)
    case rateLimited(until: Date, last: Snapshot?)
    case authProblem(AuthProblem, last: Snapshot?)
    case noCredentials
    case failed(String, last: Snapshot?)

    /// Whether the menu bar should stop showing numbers and show a symbol instead.
    ///
    /// Only states needing you to *do* something qualify. A rate limit, a throttle
    /// or a flaky connection resolves itself, so it stays out of the menu bar and
    /// lives in the popover where the detail belongs.
    var demandsAttention: Bool {
        switch self {
        case .noCredentials: return true
        case .authProblem(let problem, _): return problem.isActionable
        default: return false
        }
    }
}

enum Severity {
    case normal, warn, danger

    /// Same thresholds as the CLI status line: below 50 calm, 50–79 warn, 80+ hot.
    static func of(_ percentage: Double) -> Severity {
        if percentage >= 80 { return .danger }
        if percentage >= 50 { return .warn }
        return .normal
    }

    var color: Color {
        switch self {
        case .normal: return Color(red: 0.37, green: 0.72, blue: 0.48)
        case .warn: return Color(red: 0.91, green: 0.70, blue: 0.22)
        case .danger: return Color(red: 0.90, green: 0.28, blue: 0.30)
        }
    }

    var nsColor: NSColor {
        switch self {
        case .normal: return NSColor(red: 0.37, green: 0.72, blue: 0.48, alpha: 1)
        case .warn: return NSColor(red: 0.91, green: 0.70, blue: 0.22, alpha: 1)
        case .danger: return NSColor(red: 0.90, green: 0.28, blue: 0.30, alpha: 1)
        }
    }
}

/// Persists the last successful reading so the stale state can say how old it is.
enum SnapshotCache {
    private static var fileURL: URL {
        let directory = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("claude-usage-bar", isDirectory: true)
        SecureStore.prepareDirectory(directory)
        return directory.appendingPathComponent("last-good.json")
    }

    static func save(_ snapshot: Snapshot) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else { return }
        try? SecureStore.write(data, to: fileURL)
    }

    static func load() -> Snapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Snapshot.self, from: data)
    }
}

func describeReset(_ date: Date) -> String {
    let remaining = date.timeIntervalSinceNow
    if remaining <= 0 { return "resetting now" }

    if remaining < 86_400 {
        let hours = Int(remaining) / 3600
        let minutes = (Int(remaining) % 3600) / 60
        return hours > 0 ? "resets in \(hours)h \(minutes)m" : "resets in \(minutes)m"
    }

    let formatter = DateFormatter()
    formatter.dateFormat = "EEE HH:mm"
    return "resets \(formatter.string(from: date))"
}

func describeRemaining(_ date: Date) -> String {
    let remaining = Int(max(0, date.timeIntervalSinceNow))
    if remaining < 60 { return "\(remaining)s" }
    let minutes = remaining / 60
    let seconds = remaining % 60
    return seconds > 0 ? "\(minutes)m \(seconds)s" : "\(minutes)m"
}

func describeAge(_ date: Date) -> String {
    let elapsed = Int(max(0, Date().timeIntervalSince(date)))
    if elapsed < 60 { return "\(elapsed)s ago" }
    if elapsed < 3600 { return "\(elapsed / 60)m ago" }
    if elapsed < 86_400 { return "\(elapsed / 3600)h ago" }
    return "\(elapsed / 86_400)d ago"
}
