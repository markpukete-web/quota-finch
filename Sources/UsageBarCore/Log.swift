import Foundation

/// Where diagnostics go.
///
/// This is a seam for the same reason storage and HTTP are. Without it the test
/// suite appended its synthetic failures — fake 401s, 500s, throttles, circuit
/// openings — straight into the production `agent.log`, indistinguishable from real
/// incidents. That log is treated as authoritative evidence in `POST-MORTEM.md`, so
/// polluting it with fixtures corrupts the one record that has reliably explained
/// what actually happened.
public protocol LogSink {
    func write(_ message: String)
}

public final class FileLogSink: LogSink {
    public let fileURL: URL
    private let lock = NSLock()

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let directory = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("claude-usage-bar", isDirectory: true)
            SecureStore.prepareDirectory(directory)
            self.fileURL = directory.appendingPathComponent("agent.log")
        }
    }

    /// Synchronous under a lock rather than dispatched: an async logger loses
    /// whatever is still queued when the process dies, which is precisely when the
    /// log has to be trustworthy.
    public func write(_ message: String) {
        lock.lock()
        defer { lock.unlock() }

        // Scrubbed on the way in. Best-effort — see Redaction; the real control is
        // not passing secrets to the logger at all.
        let line = "\(Self.stamp.string(from: Date()))  \(Redaction.scrub(message))\n"
        guard let data = line.data(using: .utf8) else { return }
        SecureStore.append(data, to: fileURL)
    }
}

/// For tests. Keeps lines in memory and touches no file.
public final class InMemoryLogSink: LogSink {
    private let lock = NSLock()
    private var stored: [String] = []

    public init() {}

    public var lines: [String] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    public func write(_ message: String) {
        lock.lock(); stored.append(message); lock.unlock()
    }
}

public enum Log {
    private static let lock = NSLock()
    private static var sink: LogSink = FileLogSink()

    /// Redirects diagnostics. Tests call this in `setUp` so no fixture ever reaches
    /// the production log.
    public static func use(_ newSink: LogSink) {
        lock.lock(); sink = newSink; lock.unlock()
    }

    public static func write(_ message: String) {
        lock.lock()
        let current = sink
        lock.unlock()
        current.write(message)
    }
}
