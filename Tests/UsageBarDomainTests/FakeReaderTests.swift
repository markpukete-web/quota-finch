import XCTest
@testable import UsageBarDomain

final class FakeReaderTests: XCTestCase {
    func testSucceedReturnsReadingAndSignalsEntry() async throws {
        let reading = ProviderReading(
            windows: [
                UsageWindow(
                    id: try WindowID(validating: "w1"),
                    pool: try QuotaPool(validating: "p1"),
                    period: .session,
                    displayLabel: "5h",
                    used: try Percentage(used: 10),
                    resetsAt: Date(timeIntervalSince1970: 2000)
                )
            ],
            pools: []
        )
        let reader = try FakeReader(descriptor: FakeReader.claudeDescriptor(), behaviour: .succeed(reading))

        let result = try await reader.read()
        XCTAssertEqual(reader.readCount, 1)
        XCTAssertEqual(result.windows.count, 1)
        XCTAssertEqual(result.windows.first?.id.rawValue, "w1")
    }

    func testFailThrowsReadFailure() async throws {
        let reader = try FakeReader(
            descriptor: FakeReader.claudeDescriptor(),
            behaviour: .fail(.unavailable(.providerNotRunning))
        )

        do {
            _ = try await reader.read()
            XCTFail("Expected throw")
        } catch let failure as ReadFailure {
            XCTAssertEqual(failure, .unavailable(.providerNotRunning))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(reader.readCount, 1)
    }

    func testBlockUntilReleasedWaitsForRelease() async throws {
        let reading = ProviderReading(windows: [], pools: [])
        let reader = try FakeReader(
            descriptor: FakeReader.codexDescriptor(),
            behaviour: .blockUntilReleased(reading)
        )

        var completed = false
        let task = Task {
            let res = try await reader.read()
            completed = true
            return res
        }

        await reader.waitUntilEntered()
        XCTAssertEqual(reader.readCount, 1)
        XCTAssertFalse(completed)

        reader.release()
        let result = try await task.value
        XCTAssertTrue(completed)
        XCTAssertEqual(result.windows.count, 0)
    }

    func testWaitUntilCancelledRecordsCancellationAndResumes() async throws {
        let reader = try FakeReader(
            descriptor: FakeReader.antigravityDescriptor(),
            behaviour: .waitUntilCancelled
        )

        let task = Task {
            _ = try await reader.read()
        }

        await reader.waitUntilEntered()
        XCTAssertEqual(reader.readCount, 1)
        XCTAssertFalse(reader.observedCancellation)

        task.cancel()
        _ = try? await task.value

        XCTAssertTrue(reader.observedCancellation)
    }

    func testDistinctDescriptors() throws {
        let claude = try FakeReader.claudeDescriptor()
        let codex = try FakeReader.codexDescriptor()
        let ag = try FakeReader.antigravityDescriptor()

        XCTAssertEqual(claude.provider, .claude)
        XCTAssertEqual(codex.provider, .codex)
        XCTAssertEqual(ag.provider, .antigravity)

        XCTAssertNotEqual(claude.pollInterval, codex.pollInterval)
        XCTAssertNotEqual(codex.pollInterval, ag.pollInterval)
        XCTAssertNotEqual(claude.minimumInterval, codex.minimumInterval)
        XCTAssertNotEqual(codex.minimumInterval, ag.minimumInterval)

        let nonFree = try FakeReader.claudeDescriptor(cost: .startsModelSession)
        XCTAssertEqual(nonFree.cost, .startsModelSession)
    }
}
