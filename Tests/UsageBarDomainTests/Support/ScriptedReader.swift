import Foundation
import UsageBarDomain

/// A reader whose calls are each scripted on their own, so a test can hold two flights apart.
///
/// `FakeReader`'s `.blockUntilReleased` cannot do that: one release latch is shared by every call, and
/// cancellation opens it (`FakeReader.swift:139-143`, `:165-171`). Written for the v1.3 provider-off tests,
/// 4 Nov 2026, where an old flight and a new one are both held and released in a chosen order.
public final class ScriptedReader: UsageReader, @unchecked Sendable {
    /// One call. The test awaits `entered`, then calls `open(_:)` with the result the call returns.
    public final class Call: @unchecked Sendable {
        public let entered = AsyncLatch()
        private let gate = AsyncLatch()
        /// `true`: the call stays held until `open(_:)` even after its task is cancelled, like a reader that
        /// only checks cancellation between steps. `false`: cancellation opens the gate and the call throws
        /// `CancellationError`, unless a result was already given.
        public let ignoresCancellation: Bool
        private let lock = NSLock()
        private var result: Result<ProviderReading, any Error>?
        private var _intent: Intent?
        private var _cancelledAfterGate: Bool?

        public init(ignoresCancellation: Bool = true) {
            self.ignoresCancellation = ignoresCancellation
        }

        public func open(_ result: Result<ProviderReading, any Error>) {
            lock.lock(); self.result = result; lock.unlock()
            gate.signal()
        }

        /// The intent the call was made with, or nil if the call has not happened.
        public var intent: Intent? { lock.lock(); defer { lock.unlock() }; return _intent }

        /// `Task.isCancelled` read just after the gate opened, or nil if the gate has not opened.
        public var cancelledAfterGate: Bool? { lock.lock(); defer { lock.unlock() }; return _cancelledAfterGate }

        fileprivate func run(intent: Intent) async throws -> ProviderReading {
            lock.lock(); _intent = intent; lock.unlock()
            entered.signal()
            if ignoresCancellation {
                await gate.wait()
            } else {
                await withTaskCancellationHandler { await gate.wait() } onCancel: { gate.signal() }
            }
            lock.lock()
            _cancelledAfterGate = Task.isCancelled
            let result = self.result
            lock.unlock()
            guard let result else { throw CancellationError() }
            return try result.get()
        }
    }

    public let descriptor: ReaderDescriptor
    private let lock = NSLock()
    private var scripted: [Call]
    private var _callCount = 0

    public init(descriptor: ReaderDescriptor, calls: [Call]) {
        self.descriptor = descriptor
        self.scripted = calls
    }

    /// Every call that reached `read`, scripted or not.
    public var callCount: Int { lock.lock(); defer { lock.unlock() }; return _callCount }

    /// A call past the script fails as a transport error, so an unexpected read shows up in `callCount`
    /// and in the coordinator's state rather than hanging the test.
    public func read(intent: Intent) async throws -> ProviderReading {
        lock.lock()
        _callCount += 1
        let call = scripted.isEmpty ? nil : scripted.removeFirst()
        lock.unlock()
        guard let call else { throw ReadFailure.transport("ScriptedReader: unscripted call") }
        return try await call.run(intent: intent)
    }
}
