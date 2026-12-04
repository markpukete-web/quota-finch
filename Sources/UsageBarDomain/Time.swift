import Foundation

public protocol WallClock: Sendable {
    var now: Date { get }
}

public protocol Sleeper: Sendable {
    func sleep(for duration: Duration) async throws
}

public struct SystemWallClock: WallClock {
    public init() {}
    public var now: Date { Date() }
}

public struct SystemSleeper: Sleeper {
    public init() {}
    public func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration, clock: .continuous)
    }
}
