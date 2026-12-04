import XCTest
import Combine
import os
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class BlockingHistoryReader: UsageHistoryReading, Sendable {
    private struct State: Sendable {
        var semaphores: [DispatchSemaphore?] = []
        var readResults: [UsageHistoryRead] = []
        var onFinishCallbacks: [(@Sendable () -> Void)?] = []
        var requestedSpans: [HistorySpan] = []
        var readCount = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var requestedSpans: [HistorySpan] {
        state.withLock { $0.requestedSpans }
    }

    var readCount: Int {
        state.withLock { $0.readCount }
    }

    func queueResult(
        _ result: UsageHistoryRead,
        block: Bool = true,
        onFinish: (@Sendable () -> Void)? = nil
    ) {
        state.withLock { state in
            state.readResults.append(result)
            state.semaphores.append(block ? DispatchSemaphore(value: 0) : nil)
            state.onFinishCallbacks.append(onFinish)
        }
    }

    func releaseCall(at index: Int) {
        let sema = state.withLock { $0.semaphores[index] }
        sema?.signal()
    }

    func releaseAll() {
        let s = state.withLock { $0.semaphores }
        for sema in s {
            sema?.signal()
        }
    }

    func read(span: HistorySpan, now: Date) -> UsageHistoryRead {
        let (sema, result, onFinish) = state.withLock { state -> (DispatchSemaphore?, UsageHistoryRead, (@Sendable () -> Void)?) in
            let index = state.readCount
            state.readCount += 1
            state.requestedSpans.append(span)
            guard index < state.semaphores.count else {
                return (
                    nil,
                    UsageHistoryRead(folder: .present, hasRecording: true, samples: [], recordingStartedAt: nil, skippedLines: 0, unreadableFiles: 0),
                    nil
                )
            }
            return (state.semaphores[index], state.readResults[index], state.onFinishCallbacks[index])
        }

        sema?.wait()
        onFinish?()
        return result
    }
}

@MainActor
final class HistoryLoaderTests: XCTestCase {
    private var cancellables: Set<AnyCancellable> = []

    override func tearDown() {
        cancellables.removeAll()
        super.tearDown()
    }

    private func makeSample(t: Date, provider: ProviderID = .claude) throws -> UsageSample {
        let pool = try QuotaPool(validating: "\(provider.rawValue).pool")
        let win = UsageWindow(
            id: try WindowID(validating: "\(provider.rawValue).5h"),
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try Percentage(used: 10),
            resetsAt: t.addingTimeInterval(3600)
        )
        let snap = ProviderSnapshot(
            provider: provider,
            reading: ProviderReading(windows: [win], pools: [QuotaPoolInfo(pool: pool, displayName: "Pool")]),
            source: try SourceID(validating: "\(provider.rawValue).test"),
            sourceDisplayName: "Test",
            readAt: t
        )
        return UsageSample(v: 1, t: t, provider: provider, outcome: UsageSample.liveOutcome, snapshot: snap)
    }

    private func makeRead(tag: Date, samples: [UsageSample] = []) -> UsageHistoryRead {
        UsageHistoryRead(
            folder: .present,
            hasRecording: true,
            samples: samples,
            recordingStartedAt: tag,
            skippedLines: 0,
            unreadableFiles: 0
        )
    }

    private func defaultInputs() throws -> HistoryInputs {
        let pool = try QuotaPool(validating: "claude.pool")
        let input = HistoryProviderInput(provider: .claude, corePool: pool, pollInterval: 300)
        return HistoryInputs(registered: [input], known: [input])
    }

    // 1. testActivateLoadsFromTheReader
    func testActivateLoadsFromTheReader() throws {
        let now = Date(timeIntervalSince1970: 1_790_596_800)
        let clock = TestWallClock(now)
        let sample = try makeSample(t: now.addingTimeInterval(-100))
        let reader = BlockingHistoryReader()
        reader.queueResult(makeRead(tag: now, samples: [sample]), block: false)

        let loader = HistoryLoader(reader: reader, clock: clock, inputs: try defaultInputs())

        var publishedStates: [HistoryState] = []
        let exp = expectation(description: "loaded")
        loader.$state
            .sink { state in
                publishedStates.append(state)
                if case .loaded = state {
                    exp.fulfill()
                }
            }
            .store(in: &cancellables)

        loader.activate()

        wait(for: [exp], timeout: 5.0)
        XCTAssertTrue(loader.isActive)
        guard case .loaded(let history) = loader.state else {
            XCTFail("Expected .loaded")
            return
        }
        XCTAssertEqual(history.providers.first?.lines.first?.segments.first?.count, 1)
        XCTAssertEqual(publishedStates.first, .loading)
    }

    // 2. testMissingReaderShowsUnreadableNotNoHistory
    func testMissingReaderShowsUnreadableNotNoHistory() throws {
        let clock = TestWallClock()
        let loader = HistoryLoader(reader: nil, clock: clock, inputs: try defaultInputs())

        loader.activate()

        XCTAssertEqual(loader.state, .unreadable)
    }

    // 3. testSpanChangeDuringLoadNeverShowsTheOldSpan
    func testSpanChangeDuringLoadNeverShowsTheOldSpan() throws {
        let now = Date(timeIntervalSince1970: 1_790_596_800)
        let clock = TestWallClock(now)
        let tagDay = Date(timeIntervalSince1970: 100)
        let tagWeek = Date(timeIntervalSince1970: 200)

        let reader = BlockingHistoryReader()
        reader.queueResult(makeRead(tag: tagDay), block: true) // call 0 (.day)
        reader.queueResult(makeRead(tag: tagWeek), block: true) // call 1 (.week)

        let loader = HistoryLoader(reader: reader, clock: clock, inputs: try defaultInputs(), span: .day)

        var publishedStates: [HistoryState] = []
        loader.$state
            .sink { state in
                publishedStates.append(state)
            }
            .store(in: &cancellables)

        loader.activate()
        loader.selectSpan(.week)

        // Release call 0, then call 1
        reader.releaseCall(at: 0)

        let exp = expectation(description: "week loaded")
        loader.$state
            .sink { state in
                if case .loaded(let h) = state, h.recordingStartedAt == tagWeek {
                    exp.fulfill()
                }
            }
            .store(in: &cancellables)

        // Give detached task a moment to enter call 1, then release it
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            reader.releaseCall(at: 1)
        }

        wait(for: [exp], timeout: 5.0)

        // Check that no state with tagDay was ever published after .week was selected
        for state in publishedStates {
            if case .loaded(let h) = state {
                XCTAssertNotEqual(h.recordingStartedAt, tagDay)
            }
        }
        XCTAssertEqual(reader.requestedSpans, [.day, .week])
    }

    // 4. testDayWeekDayNeverPublishesTheFirstDayLoad
    func testDayWeekDayNeverPublishesTheFirstDayLoad() throws {
        let now = Date(timeIntervalSince1970: 1_790_596_800)
        let clock = TestWallClock(now)
        let tag1 = Date(timeIntervalSince1970: 100)
        let tag3 = Date(timeIntervalSince1970: 300)

        let reader = BlockingHistoryReader()
        reader.queueResult(makeRead(tag: tag1), block: true)
        reader.queueResult(makeRead(tag: tag3), block: true) // call 2 will request .day

        let loader = HistoryLoader(reader: reader, clock: clock, inputs: try defaultInputs(), span: .day)

        var loadedTags: [Date] = []
        loader.$state
            .sink { state in
                if case .loaded(let h) = state, let tag = h.recordingStartedAt {
                    loadedTags.append(tag)
                }
            }
            .store(in: &cancellables)

        loader.activate()
        loader.selectSpan(.week)
        loader.selectSpan(.day)

        reader.releaseCall(at: 0)

        let exp = expectation(description: "final loaded")
        loader.$state
            .sink { state in
                if case .loaded(let h) = state, h.recordingStartedAt == tag3 {
                    exp.fulfill()
                }
            }
            .store(in: &cancellables)

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            reader.releaseCall(at: 1)
        }

        wait(for: [exp], timeout: 5.0)

        XCTAssertFalse(loadedTags.contains(tag1))
        XCTAssertEqual(loadedTags.last, tag3)
    }

    // 5. testDeactivateAndReactivateNeverPublishesTheLoadFromBefore
    func testDeactivateAndReactivateNeverPublishesTheLoadFromBefore() throws {
        let now = Date(timeIntervalSince1970: 1_790_596_800)
        let clock = TestWallClock(now)
        let tag1 = Date(timeIntervalSince1970: 100)
        let tag2 = Date(timeIntervalSince1970: 200)

        let reader = BlockingHistoryReader()
        reader.queueResult(makeRead(tag: tag1), block: true)
        reader.queueResult(makeRead(tag: tag2), block: true)

        let loader = HistoryLoader(reader: reader, clock: clock, inputs: try defaultInputs())

        var loadedTags: [Date] = []
        loader.$state
            .sink { state in
                if case .loaded(let h) = state, let tag = h.recordingStartedAt {
                    loadedTags.append(tag)
                }
            }
            .store(in: &cancellables)

        loader.activate()
        loader.deactivate()
        clock.advance(by: 300)
        loader.activate()

        reader.releaseCall(at: 0)

        let exp = expectation(description: "call 2 loaded")
        loader.$state
            .sink { state in
                if case .loaded(let h) = state, h.recordingStartedAt == tag2 {
                    exp.fulfill()
                }
            }
            .store(in: &cancellables)

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            reader.releaseCall(at: 1)
        }

        wait(for: [exp], timeout: 5.0)

        XCTAssertFalse(loadedTags.contains(tag1))
        XCTAssertEqual(loadedTags.last, tag2)
    }

    // F6. `isActive` stays as defence in depth beside the deactivation generation bump.
    func testCompletionWhileInactiveNeverPublishes() async throws {
        let reader = BlockingHistoryReader()
        reader.queueResult(makeRead(tag: Date(timeIntervalSince1970: 100)))

        let loader = HistoryLoader(reader: reader, clock: TestWallClock(), inputs: try defaultInputs())
        let finishCompleted = expectation(description: "inactive load finish completed")
        loader.finishHook = { finishCompleted.fulfill() }
        var deactivated = false
        var publishedAfterDeactivation = false
        loader.$state
            .sink { _ in
                if deactivated { publishedAfterDeactivation = true }
            }
            .store(in: &cancellables)

        loader.activate()
        loader.deactivate()
        deactivated = true
        reader.releaseCall(at: 0)

        await fulfillment(of: [finishCompleted], timeout: 5)

        XCTAssertEqual(reader.readCount, 1)
        XCTAssertFalse(publishedAfterDeactivation)
    }

    // 6. testNewerReloadSupersedesTheInFlightLoad
    func testNewerReloadSupersedesTheInFlightLoad() throws {
        let now = Date(timeIntervalSince1970: 1_790_596_800)
        let clock = TestWallClock(now)
        let tag1 = Date(timeIntervalSince1970: 100)
        let tag2 = Date(timeIntervalSince1970: 200)

        let reader = BlockingHistoryReader()
        reader.queueResult(makeRead(tag: tag1), block: true)
        reader.queueResult(makeRead(tag: tag2), block: true)

        let loader = HistoryLoader(reader: reader, clock: clock, inputs: try defaultInputs())

        var loadedTags: [Date] = []
        loader.$state
            .sink { state in
                if case .loaded(let h) = state, let tag = h.recordingStartedAt {
                    loadedTags.append(tag)
                }
            }
            .store(in: &cancellables)

        loader.activate()
        loader.reload()

        reader.releaseCall(at: 0)

        let exp = expectation(description: "call 2 loaded")
        loader.$state
            .sink { state in
                if case .loaded(let h) = state, h.recordingStartedAt == tag2 {
                    exp.fulfill()
                }
            }
            .store(in: &cancellables)

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            reader.releaseCall(at: 1)
        }

        wait(for: [exp], timeout: 5.0)

        XCTAssertFalse(loadedTags.contains(tag1))
        XCTAssertEqual(loadedTags.last, tag2)
    }

    // 7. testSameSpanReloadKeepsTheLastResultUntilTheNewerOneArrives
    func testSameSpanReloadKeepsTheLastResultUntilTheNewerOneArrives() throws {
        let now = Date(timeIntervalSince1970: 1_790_596_800)
        let clock = TestWallClock(now)
        let tagA = Date(timeIntervalSince1970: 100)
        let tagB = Date(timeIntervalSince1970: 200)

        let reader = BlockingHistoryReader()
        reader.queueResult(makeRead(tag: tagA), block: false)
        reader.queueResult(makeRead(tag: tagB), block: true)

        let loader = HistoryLoader(reader: reader, clock: clock, inputs: try defaultInputs())

        let exp1 = expectation(description: "call 1 finished")
        loader.$state
            .sink { state in
                if case .loaded(let h) = state, h.recordingStartedAt == tagA {
                    exp1.fulfill()
                }
            }
            .store(in: &cancellables)

        loader.activate()
        wait(for: [exp1], timeout: 5.0)

        clock.advance(by: 300)
        loader.reload()

        // State must remain .loaded(A), not .loading!
        if case .loaded(let h) = loader.state {
            XCTAssertEqual(h.recordingStartedAt, tagA)
        } else {
            XCTFail("Expected state to stay .loaded(A)")
        }

        let exp2 = expectation(description: "call 2 finished")
        loader.$state
            .sink { state in
                if case .loaded(let h) = state, h.recordingStartedAt == tagB {
                    exp2.fulfill()
                }
            }
            .store(in: &cancellables)

        reader.releaseCall(at: 1)
        wait(for: [exp2], timeout: 5.0)
    }

    // 8. testReloadDoesNothingWhileInactive
    func testReloadDoesNothingWhileInactive() throws {
        let clock = TestWallClock()
        let reader = BlockingHistoryReader()
        let noRead = expectation(description: "inactive reload does not call the reader")
        noRead.isInverted = true
        reader.queueResult(makeRead(tag: clock.now), block: false, onFinish: { noRead.fulfill() })
        let loader = HistoryLoader(reader: reader, clock: clock, inputs: try defaultInputs())

        loader.reload()
        wait(for: [noRead], timeout: 0.5)

        XCTAssertEqual(reader.readCount, 0)
        XCTAssertFalse(loader.isActive)
    }

    // 9. testActivateCanStartOnAGivenSpan
    func testActivateCanStartOnAGivenSpan() throws {
        let clock = TestWallClock()
        let reader = BlockingHistoryReader()
        reader.queueResult(makeRead(tag: Date()), block: false)

        let loader = HistoryLoader(reader: reader, clock: clock, inputs: try defaultInputs(), span: .day)

        let exp = expectation(description: "loaded")
        loader.$state
            .sink { state in
                if case .loaded = state { exp.fulfill() }
            }
            .store(in: &cancellables)

        loader.activate(span: .week)
        XCTAssertEqual(loader.span, .week)

        wait(for: [exp], timeout: 5.0)
        XCTAssertEqual(reader.requestedSpans.first, .week)
    }
}
