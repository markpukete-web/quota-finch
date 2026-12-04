import Foundation
import UsageBarDomain
import UsageBarProviders
@testable import UsageBarRuntime

final class RecordingSecurityRunner: SecurityProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var callCount = 0
    private(set) var recordedURL: URL?
    private(set) var recordedArgs: [String]?
    private(set) var recordedTimeout: TimeInterval?

    var stubbedOutput: SecurityExecutionOutput?
    var stubbedError: Error?

    func run(executableURL: URL, arguments: [String], timeout: TimeInterval) throws -> SecurityExecutionOutput {
        lock.lock()
        defer { lock.unlock() }
        callCount += 1
        recordedURL = executableURL
        recordedArgs = arguments
        recordedTimeout = timeout

        if let error = stubbedError {
            throw error
        }
        return stubbedOutput ?? SecurityExecutionOutput(
            termination: .exit(0),
            stdoutData: Data("{\"kind\":\"success\",\"v\":2,\"windows\":[{\"id\":\"claude.five-hour\",\"reset_unix_seconds\":1770000000,\"used\":50}]}\n".utf8),
            stderr: ""
        )
    }
}
