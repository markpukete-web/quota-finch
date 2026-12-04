import Foundation
import UsageBarDomain
@testable import UsageBarProviders

public enum FakeBehaviour: Sendable {
    case succeed(ProviderReading)
    case fail(ReadFailure)
    case failGeneric(any Error & Sendable)
    case blockUntilReleased(ProviderReading)
    case waitUntilCancelled
}

public final class AsyncLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var isSignaled = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func signal() {
        lock.lock()
        isSignaled = true
        let list = continuations
        continuations.removeAll()
        lock.unlock()
        for c in list {
            c.resume()
        }
    }

    public func reset() {
        lock.lock()
        isSignaled = false
        lock.unlock()
    }

    private func checkSignaled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isSignaled
    }

    public func wait() async {
        if checkSignaled() { return }

        await withCheckedContinuation { continuation in
            lock.lock()
            if isSignaled {
                lock.unlock()
                continuation.resume()
            } else {
                continuations.append(continuation)
                lock.unlock()
            }
        }
    }

    // Hang guard that polls a signal and never decides the order of events.
    public func wait(timeoutSeconds: Double) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int(timeoutSeconds * 1000))
        while ContinuousClock.now < deadline {
            if checkSignaled() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return checkSignaled()
    }
}

public final class FakeReader: UsageReader, @unchecked Sendable {
    public let descriptor: ReaderDescriptor
    private let lock = NSLock()
    private var behaviour: FakeBehaviour
    private var _readCount = 0
    private var _observedCancellation = false
    private let enterLatch = AsyncLatch()
    private let releaseLatch = AsyncLatch()
    private var cancelContinuations: [CheckedContinuation<ProviderReading, Error>] = []

    public init(descriptor: ReaderDescriptor, behaviour: FakeBehaviour = .succeed(ProviderReading(windows: [], pools: []))) {
        self.descriptor = descriptor
        self.behaviour = behaviour
    }

    public var readCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _readCount
    }

    public var observedCancellation: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _observedCancellation
    }

    public func setBehaviour(_ newBehaviour: FakeBehaviour) {
        lock.lock()
        defer { lock.unlock() }
        self.behaviour = newBehaviour
    }

    public func waitUntilEntered() async {
        await enterLatch.wait()
    }

    public func release() {
        releaseLatch.signal()
    }

    private func recordReadEntry() -> FakeBehaviour {
        lock.lock()
        defer { lock.unlock() }
        _readCount += 1
        return behaviour
    }

    private func registerCancelContinuation(_ continuation: CheckedContinuation<ProviderReading, Error>) {
        lock.lock()
        defer { lock.unlock() }
        if Task.isCancelled {
            _observedCancellation = true
            continuation.resume(throwing: CancellationError())
            return
        }
        cancelContinuations.append(continuation)
    }

    private func handleCancellation() {
        lock.lock()
        _observedCancellation = true
        let list = cancelContinuations
        cancelContinuations.removeAll()
        lock.unlock()
        for c in list {
            c.resume(throwing: CancellationError())
        }
    }

    private func handleBlockCancellation() {
        lock.lock()
        _observedCancellation = true
        lock.unlock()
        releaseLatch.signal()
    }

    public func read(intent: Intent) async throws -> ProviderReading {
        try await read()
    }

    public func read() async throws -> ProviderReading {
        let currentBehaviour = recordReadEntry()

        enterLatch.signal()

        switch currentBehaviour {
        case .succeed(let reading):
            return reading

        case .fail(let failure):
            throw failure

        case .failGeneric(let error):
            throw error

        case .blockUntilReleased(let reading):
            await withTaskCancellationHandler {
                await releaseLatch.wait()
            } onCancel: {
                self.handleBlockCancellation()
            }
            return reading

        case .waitUntilCancelled:
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    self.registerCancelContinuation(continuation)
                }
            } onCancel: {
                self.handleCancellation()
            }
        }
    }
}

public extension FakeReader {
    static func claudeDescriptor(cost: CollectionCost = .free) throws -> ReaderDescriptor {
        try ReaderDescriptor(
            provider: .claude,
            presentation: ProviderPresentation(
                displayName: "Claude",
                compactLabel: "CL",
                accessibilityName: "Claude",
                corePool: ClaudeUsageDecoder.subscriptionPoolID
            ),
            source: try SourceID(validating: "claude.oauth.usage"),
            sourceDisplayName: "Claude OAuth",
            cost: cost,
            pollInterval: 300,
            minimumInterval: 30
        )
    }

    static func codexDescriptor(cost: CollectionCost = .free) throws -> ReaderDescriptor {
        try ReaderDescriptor(
            provider: .codex,
            presentation: ProviderPresentation(
                displayName: "Codex",
                compactLabel: "CX",
                accessibilityName: "Codex",
                corePool: CodexUsageDecoder.subscriptionPoolID
            ),
            source: try SourceID(validating: "codex.oauth.usage"),
            sourceDisplayName: "Codex OAuth",
            cost: cost,
            pollInterval: 120,
            minimumInterval: 15
        )
    }

    static func antigravityDescriptor(cost: CollectionCost = .free) throws -> ReaderDescriptor {
        try ReaderDescriptor(
            provider: .antigravity,
            presentation: ProviderPresentation(
                displayName: "Antigravity",
                compactLabel: "AG",
                accessibilityName: "Antigravity",
                corePool: try QuotaPool(validating: "gemini")
            ),
            source: try SourceID(validating: "antigravity.local.quota-summary"),
            sourceDisplayName: "Antigravity Language Server",
            cost: cost,
            pollInterval: 60,
            minimumInterval: 5
        )
    }
}
