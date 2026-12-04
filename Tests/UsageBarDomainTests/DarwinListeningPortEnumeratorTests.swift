import Darwin
import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders
@testable import UsageBarRuntime

private final class AlwaysAliveProcessEnumerator: ProcessEnumerator, @unchecked Sendable {
    func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
        []
    }

    func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? {
        nil
    }

    func isAlive(_ process: ProcessHandle) throws -> Bool {
        true
    }
}

private final class CustomProcessEnumerator: ProcessEnumerator, @unchecked Sendable {
    private let isAliveHandler: @Sendable (ProcessHandle) throws -> Bool

    init(isAliveHandler: @escaping @Sendable (ProcessHandle) throws -> Bool) {
        self.isAliveHandler = isAliveHandler
    }

    func processes(matchingExecutable path: String) throws -> [ProcessHandle] {
        []
    }

    func secretFlag(_ flag: ProcessSecretFlag, for process: ProcessHandle) throws -> SecretString? {
        nil
    }

    func isAlive(_ process: ProcessHandle) throws -> Bool {
        try isAliveHandler(process)
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        defer { lock.unlock() }
        count += 1
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class ValueBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var internalValue: T

    init(_ value: T) {
        self.internalValue = value
    }

    var value: T {
        get {
            lock.lock()
            defer { lock.unlock() }
            return internalValue
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            internalValue = newValue
        }
    }
}

private func makeFDListRunner(
    records: [proc_fdinfo],
    advertisedBytes: Int32? = nil,
    populatedBytes: Int32? = nil,
    err: Int32 = 0,
    onCall: (@Sendable () -> Void)? = nil
) -> DarwinListeningPortEnumerator.FDListRunner {
    let stride = Int32(MemoryLayout<proc_fdinfo>.stride)
    let advertised = advertisedBytes ?? Int32(records.count) * stride
    return { _, buffer, size in
        onCall?()
        guard let buffer else {
            return DarwinListeningPortEnumerator.LibprocResult(returned: advertised, err: err)
        }
        let writable = min(Int(size / stride), records.count)
        buffer.withMemoryRebound(to: proc_fdinfo.self, capacity: max(writable, 1)) { destination in
            for index in 0..<writable { destination[index] = records[index] }
        }
        return DarwinListeningPortEnumerator.LibprocResult(
            returned: populatedBytes ?? Int32(writable) * stride, err: err
        )
    }
}

private func makeFDInfoRunner(
    _ table: [Int32: socket_fdinfo],
    missingError: Int32 = EBADF,
    returnedOverride: Int32? = nil,
    err: Int32 = 0,
    onCall: (@Sendable () -> Void)? = nil
) -> DarwinListeningPortEnumerator.FDInfoRunner {
    return { _, fd, buffer, size in
        onCall?()
        guard var info = table[fd] else {
            return DarwinListeningPortEnumerator.LibprocResult(returned: 0, err: missingError)
        }
        guard let buffer else {
            return DarwinListeningPortEnumerator.LibprocResult(returned: 0, err: EINVAL)
        }
        withUnsafeBytes(of: &info) { source in
            buffer.copyMemory(from: source.baseAddress!, byteCount: min(Int(size), source.count))
        }
        return DarwinListeningPortEnumerator.LibprocResult(returned: returnedOverride ?? size, err: err)
    }
}

private func makeDescriptor(fd: Int32, type: Int32) -> proc_fdinfo {
    var record = proc_fdinfo()
    record.proc_fd = fd
    record.proc_fdtype = UInt32(type)
    return record
}

private func makeSocketInfo(
    kind: Int32 = Int32(SOCKINFO_TCP),
    state: Int32 = TSI_S_LISTEN,
    port: UInt16,
    ipv4: in_addr_t? = inet_addr("127.0.0.1"),
    vflag: UInt8 = UInt8(INI_IPV4)
) -> socket_fdinfo {
    var info = socket_fdinfo()
    info.psi.soi_kind = kind
    info.psi.soi_proto.pri_tcp.tcpsi_state = state
    info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport = Int32(port.bigEndian)
    info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_vflag = vflag
    if let ipv4 {
        info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr = ipv4
    }
    return info
}

final class DarwinListeningPortEnumeratorTests: XCTestCase {
    private let liveHandle = ProcessHandle(
        pid: 4242,
        startTime: Date(timeIntervalSince1970: 1700000000),
        startTimeMicros: 1_700_000_000_000_000,
        executablePath: "/usr/local/bin/dummy"
    )

    // MARK: - Load-Bearing & Error Classification Tests

    func testSizeQueryReturningZeroWithEPERMThrowsInsteadOfReturningEmpty() throws {
        let populateCounter = CallCounter()
        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: { _, buffer, _ in
                if buffer == nil {
                    return DarwinListeningPortEnumerator.LibprocResult(returned: 0, err: EPERM)
                } else {
                    populateCounter.increment()
                    return DarwinListeningPortEnumerator.LibprocResult(returned: 8, err: 0)
                }
            },
            fdInfoRunner: makeFDInfoRunner([:])
        )
        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .enumerationFailed(let message) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("permission denied"))
            XCTAssertTrue(message.contains("size query"))
        }
        XCTAssertEqual(populateCounter.value, 0, "Populate call must never be made when size query fails")
    }

    func testNonPositivePIDThrows() throws {
        let callCounter = CallCounter()
        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: { _, _, _ in
                callCounter.increment()
                return DarwinListeningPortEnumerator.LibprocResult(returned: 0, err: 0)
            },
            fdInfoRunner: { _, _, _, _ in
                callCounter.increment()
                return DarwinListeningPortEnumerator.LibprocResult(returned: 0, err: 0)
            }
        )

        let zeroHandle = ProcessHandle(pid: 0, startTime: Date(), startTimeMicros: 1_000_000_000, executablePath: "/bin/app")
        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: zeroHandle)) { error in
            guard case .enumerationFailed(let message) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("positive integer"))
        }
        XCTAssertEqual(callCounter.value, 0, "Non-positive PID must not invoke libproc")
    }

    func testDeadHandleBeforeScanThrowsAndCallsNoLibproc() throws {
        let callCounter = CallCounter()
        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: CustomProcessEnumerator { _ in false },
            fdListRunner: { _, _, _ in
                callCounter.increment()
                return DarwinListeningPortEnumerator.LibprocResult(returned: 0, err: 0)
            },
            fdInfoRunner: { _, _, _, _ in
                callCounter.increment()
                return DarwinListeningPortEnumerator.LibprocResult(returned: 0, err: 0)
            }
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .processGone = error as? ProcessInspectionError else {
                return XCTFail("expected processGone, got \(error)")
            }
        }
        XCTAssertEqual(callCounter.value, 0, "Dead handle before scan must not invoke libproc")
    }

    func testHandleDyingAfterScanThrows() throws {
        let isAliveCount = ValueBox(0)
        let desc = makeDescriptor(fd: 3, type: 1)
        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: CustomProcessEnumerator { _ in
                let count = isAliveCount.value
                isAliveCount.value = count + 1
                return count == 0 // true before scan, false after scan
            },
            fdListRunner: makeFDListRunner(records: [desc]),
            fdInfoRunner: makeFDInfoRunner([:])
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .processGone = error as? ProcessInspectionError else {
                return XCTFail("expected processGone, got \(error)")
            }
        }
    }

    func testSizeQueryZeroWithNoErrnoThrows() throws {
        let desc = makeDescriptor(fd: 3, type: 1)
        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [desc], advertisedBytes: 0, populatedBytes: 8, err: 0),
            fdInfoRunner: makeFDInfoRunner([:])
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .enumerationFailed(let message) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("size query"))
        }
    }

    func testSizeQueryESRCHThrowsProcessGone() throws {
        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [], advertisedBytes: 0, err: ESRCH),
            fdInfoRunner: makeFDInfoRunner([:])
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .processGone = error as? ProcessInspectionError else {
                return XCTFail("expected processGone, got \(error)")
            }
        }
    }

    func testSizeQueryEACCESThrowsPermissionDenied() throws {
        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [], advertisedBytes: 0, err: EACCES),
            fdInfoRunner: makeFDInfoRunner([:])
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .enumerationFailed(let message) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("permission denied"))
        }
    }

    // MARK: - Bounds, Alignment & Truncation Tests

    func testAdvertisedBytesAboveCeilingThrows() throws {
        let populateCounter = CallCounter()
        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: { _, buffer, _ in
                if buffer == nil {
                    return DarwinListeningPortEnumerator.LibprocResult(
                        returned: DarwinListeningPortEnumerator.maxFDTableBytes, err: 0
                    )
                } else {
                    populateCounter.increment()
                    return DarwinListeningPortEnumerator.LibprocResult(returned: 8, err: 0)
                }
            },
            fdInfoRunner: makeFDInfoRunner([:])
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .enumerationFailed(let message) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("above the inspection ceiling"))
        }
        XCTAssertEqual(populateCounter.value, 0, "Populate call must never be made when size exceeds ceiling")
    }

    func testAdvertisedBytesNearInt32MaxThrowsWithoutTrapping() throws {
        let populateCounter = CallCounter()
        let nearMax: Int32 = 2_147_483_640 // Aligned, positive, 8 below Int32.max
        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: { _, buffer, _ in
                if buffer == nil {
                    return DarwinListeningPortEnumerator.LibprocResult(returned: nearMax, err: 0)
                } else {
                    populateCounter.increment()
                    return DarwinListeningPortEnumerator.LibprocResult(returned: 8, err: 0)
                }
            },
            fdInfoRunner: makeFDInfoRunner([:])
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .enumerationFailed(let message) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("above the inspection ceiling"))
        }
        XCTAssertEqual(populateCounter.value, 0, "Populate call must never be made on near-Int32.max size")
    }

    func testAdvertisedBytesJustUnderCeilingIsAccepted() throws {
        let stride = Int32(MemoryLayout<proc_fdinfo>.stride)
        let justUnder = DarwinListeningPortEnumerator.maxFDTableBytes - stride // 1_048_568
        let descriptor = makeDescriptor(fd: 3, type: 1) // Non-socket record

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(
                records: [descriptor],
                advertisedBytes: justUnder,
                populatedBytes: stride
            ),
            fdInfoRunner: makeFDInfoRunner([:])
        )

        let ports = try enumerator.listeningTCPPorts(for: liveHandle)
        XCTAssertEqual(ports, [])
    }

    func testAdvertisedBytesNotStrideAlignedThrows() throws {
        let populateCounter = CallCounter()
        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: { _, buffer, _ in
                if buffer == nil {
                    return DarwinListeningPortEnumerator.LibprocResult(returned: 12, err: 0)
                } else {
                    populateCounter.increment()
                    return DarwinListeningPortEnumerator.LibprocResult(returned: 8, err: 0)
                }
            },
            fdInfoRunner: makeFDInfoRunner([:])
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .enumerationFailed(let message) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("not a whole number of records"))
        }
        XCTAssertEqual(populateCounter.value, 0, "Populate call must not be made when advertised size is not stride-aligned")
    }

    func testPopulatedBytesNotDivisibleByStrideThrows() throws {
        let descriptor = makeDescriptor(fd: 3, type: Int32(PROX_FDTYPE_SOCKET))
        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [descriptor], advertisedBytes: 8, populatedBytes: 7),
            fdInfoRunner: makeFDInfoRunner([:])
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .enumerationFailed(let message) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("not a whole number of records"))
        }
    }

    func testPopulatedBytesExactlyFillingCapacityThrows() throws {
        let advertised: Int32 = 8

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: { _, buffer, size in
                if buffer == nil {
                    return DarwinListeningPortEnumerator.LibprocResult(returned: advertised, err: 0)
                } else {
                    // Populate call fills entire supplied buffer capacity
                    return DarwinListeningPortEnumerator.LibprocResult(returned: size, err: 0)
                }
            },
            fdInfoRunner: makeFDInfoRunner([:])
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .enumerationFailed(let message) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("may be truncated"))
        }
    }

    func testPopulatedZeroWithEPERMThrows() throws {
        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: { _, buffer, _ in
                if buffer == nil {
                    return DarwinListeningPortEnumerator.LibprocResult(returned: 8, err: 0)
                } else {
                    return DarwinListeningPortEnumerator.LibprocResult(returned: 0, err: EPERM)
                }
            },
            fdInfoRunner: makeFDInfoRunner([:])
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .enumerationFailed(let message) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("permission denied"))
        }
    }

    // MARK: - FD Inspection, Filtering & Sockets

    func testNonSocketDescriptorsAreSkippedWithoutFDInfoCall() throws {
        let fdInfoCounter = CallCounter()
        let vnodeDesc = makeDescriptor(fd: 3, type: 1) // Non-socket (e.g. PROX_FDTYPE_VNODE)

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [vnodeDesc]),
            fdInfoRunner: makeFDInfoRunner([:], onCall: { fdInfoCounter.increment() })
        )

        let ports = try enumerator.listeningTCPPorts(for: liveHandle)
        XCTAssertEqual(ports, [])
        XCTAssertEqual(fdInfoCounter.value, 0, "Non-socket descriptors must not trigger proc_pidfdinfo")
    }

    func testShortFDInfoReadThrows() throws {
        let socketDesc = makeDescriptor(fd: 3, type: Int32(PROX_FDTYPE_SOCKET))
        let sockInfo = makeSocketInfo(port: 50000)

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [socketDesc]),
            fdInfoRunner: makeFDInfoRunner([3: sockInfo], returnedOverride: 791)
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .enumerationFailed(let message) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("expected 792"))
        }
    }

    func testEBADFOnOneDescriptorIsBenignAndScanContinues() throws {
        let fdInfoCounter = CallCounter()
        let desc3 = makeDescriptor(fd: 3, type: Int32(PROX_FDTYPE_SOCKET))
        let desc9 = makeDescriptor(fd: 9, type: Int32(PROX_FDTYPE_SOCKET))
        let sock3 = makeSocketInfo(port: 55000)

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [desc3, desc9]),
            fdInfoRunner: makeFDInfoRunner([3: sock3], missingError: EBADF, onCall: { fdInfoCounter.increment() })
        )

        let ports = try enumerator.listeningTCPPorts(for: liveHandle)
        XCTAssertEqual(ports, [55000])
        XCTAssertEqual(fdInfoCounter.value, 2, "Must inspect both descriptors exactly once with no rescan")
    }

    func testFDInfoEPERMThrows() throws {
        let desc3 = makeDescriptor(fd: 3, type: Int32(PROX_FDTYPE_SOCKET))

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [desc3]),
            fdInfoRunner: makeFDInfoRunner([:], missingError: EPERM)
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .enumerationFailed(let message) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("permission denied"))
        }
    }

    func testNonTCPSocketIsIgnored() throws {
        let desc3 = makeDescriptor(fd: 3, type: Int32(PROX_FDTYPE_SOCKET))
        let nonTCP = makeSocketInfo(kind: Int32(SOCKINFO_IN), state: TSI_S_LISTEN, port: 50000)

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [desc3]),
            fdInfoRunner: makeFDInfoRunner([3: nonTCP])
        )

        let ports = try enumerator.listeningTCPPorts(for: liveHandle)
        XCTAssertEqual(ports, [])
    }

    func testEstablishedTCPSocketIsIgnored() throws {
        let desc3 = makeDescriptor(fd: 3, type: Int32(PROX_FDTYPE_SOCKET))
        let established = makeSocketInfo(kind: Int32(SOCKINFO_TCP), state: TSI_S_ESTABLISHED, port: 50000)

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [desc3]),
            fdInfoRunner: makeFDInfoRunner([3: established])
        )

        let ports = try enumerator.listeningTCPPorts(for: liveHandle)
        XCTAssertEqual(ports, [])
    }

    func testDuplicatePortsCollapse() throws {
        let desc1 = makeDescriptor(fd: 3, type: Int32(PROX_FDTYPE_SOCKET))
        let desc2 = makeDescriptor(fd: 4, type: Int32(PROX_FDTYPE_SOCKET))
        let desc3 = makeDescriptor(fd: 5, type: Int32(PROX_FDTYPE_SOCKET))

        let sock1 = makeSocketInfo(port: 51000)
        let sock2 = makeSocketInfo(port: 50000)
        let sock3 = makeSocketInfo(port: 51000)

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [desc1, desc2, desc3]),
            fdInfoRunner: makeFDInfoRunner([3: sock1, 4: sock2, 5: sock3])
        )

        let ports = try enumerator.listeningTCPPorts(for: liveHandle)
        XCTAssertEqual(ports, [50000, 51000])
    }

    func testNormalisePortsSortsAndDeduplicates() {
        let input = [55000, 51000, 53000, 51000, 50000]
        let output = DarwinListeningPortEnumerator.normalisePorts(input)
        XCTAssertEqual(output, [50000, 51000, 53000, 55000])
    }

    func testPositiveReturnIgnoresStaleErrno() throws {
        let desc = makeDescriptor(fd: 3, type: Int32(PROX_FDTYPE_SOCKET))
        let sock = makeSocketInfo(port: 50000)

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [desc], err: EPERM),
            fdInfoRunner: makeFDInfoRunner([3: sock], returnedOverride: 792, err: EPERM)
        )

        let ports = try enumerator.listeningTCPPorts(for: liveHandle)
        XCTAssertEqual(ports, [50000])
    }

    func testCaptureFDListClearsErrnoBeforeCallAndCapturesAfter() {
        let entryErrno = ValueBox<Int32>(-1)
        errno = ESRCH
        let result = DarwinListeningPortEnumerator.captureFDList(pid: 42, buffer: nil, size: 0) { _, _, _, _, _ in
            entryErrno.value = errno
            errno = EPERM
            return 0
        }
        XCTAssertEqual(entryErrno.value, 0, "captureFDList must clear errno before raw call")
        XCTAssertEqual(result.err, EPERM, "captureFDList must capture errno after raw call")
        XCTAssertEqual(result.returned, 0)
    }

    func testCaptureFDInfoClearsErrnoBeforeCallAndCapturesAfter() {
        let entryErrno = ValueBox<Int32>(-1)
        errno = ESRCH
        let result = DarwinListeningPortEnumerator.captureFDInfo(pid: 42, fd: 3, buffer: nil, size: 0) { _, _, _, _, _ in
            entryErrno.value = errno
            errno = EPERM
            return 0
        }
        XCTAssertEqual(entryErrno.value, 0, "captureFDInfo must clear errno before raw call")
        XCTAssertEqual(result.err, EPERM, "captureFDInfo must capture errno after raw call")
        XCTAssertEqual(result.returned, 0)
    }

    func testPortZeroThrows() throws {
        let desc = makeDescriptor(fd: 3, type: Int32(PROX_FDTYPE_SOCKET))
        let sock = makeSocketInfo(port: 0)

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [desc]),
            fdInfoRunner: makeFDInfoRunner([3: sock])
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .enumerationFailed(let message) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("reported port 0"))
        }
    }

    func testZeroListeningSocketsReportsCompletedOutcome() throws {
        let observedOutcome = ValueBox<DarwinListeningPortEnumerator.ScanOutcome?>(nil)
        let observedProcess = ValueBox<ProcessHandle?>(nil)
        let desc = makeDescriptor(fd: 3, type: 1) // Non-socket

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [desc]),
            fdInfoRunner: makeFDInfoRunner([:]),
            observer: { process, outcome in
                observedProcess.value = process
                observedOutcome.value = outcome
            }
        )

        _ = try enumerator.listeningTCPPorts(for: liveHandle)
        XCTAssertEqual(observedOutcome.value, .completedWithNoListeningSockets)
        XCTAssertEqual(observedProcess.value, liveHandle)
    }

    func testFoundPortsReportsCount() throws {
        let observedOutcome = ValueBox<DarwinListeningPortEnumerator.ScanOutcome?>(nil)
        let desc1 = makeDescriptor(fd: 3, type: Int32(PROX_FDTYPE_SOCKET))
        let desc2 = makeDescriptor(fd: 4, type: Int32(PROX_FDTYPE_SOCKET))
        let sock1 = makeSocketInfo(port: 50000)
        let sock2 = makeSocketInfo(port: 50001)

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [desc1, desc2]),
            fdInfoRunner: makeFDInfoRunner([3: sock1, 4: sock2]),
            observer: { _, outcome in
                observedOutcome.value = outcome
            }
        )

        _ = try enumerator.listeningTCPPorts(for: liveHandle)
        XCTAssertEqual(observedOutcome.value, .foundPorts(count: 2))
    }

    // MARK: - Step 8: Concrete & Recording Seam Tests

    func testConcreteListeningTCPPortsWithOwnedListener() throws {
        let listenSock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard listenSock >= 0 else {
            return XCTFail("Failed to create socket")
        }
        defer { Darwin.close(listenSock) }

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = 0
        sin.sin_addr.s_addr = inet_addr("127.0.0.1")

        var bindAddr = sin
        let bindRes = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(listenSock, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            return XCTFail("bind failed: \(errno)")
        }
        guard Darwin.listen(listenSock, 5) == 0 else {
            return XCTFail("listen failed: \(errno)")
        }

        var assignedSin = sockaddr_in()
        var assignedLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &assignedSin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.getsockname(listenSock, saPtr, &assignedLen)
            }
        }
        let assignedPort = Int(UInt16(bigEndian: assignedSin.sin_port))
        XCTAssertGreaterThan(assignedPort, 0)

        let procEnum = DarwinProcessEnumerator()
        guard let currentHandle = try procEnum.currentProcessHandle() else {
            return XCTFail("Could not get current process handle")
        }

        let enumerator = DarwinListeningPortEnumerator(processEnumerator: procEnum)
        let ports = try enumerator.listeningTCPPorts(for: currentHandle)
        XCTAssertTrue(ports.contains(assignedPort), "Concrete scan must discover bound port \(assignedPort), found: \(ports)")
    }

    func testListenerOnOtherAddressIsNotReturned() throws {
        let desc1 = makeDescriptor(fd: 3, type: Int32(PROX_FDTYPE_SOCKET))
        let desc2 = makeDescriptor(fd: 4, type: Int32(PROX_FDTYPE_SOCKET))
        let desc3 = makeDescriptor(fd: 5, type: Int32(PROX_FDTYPE_SOCKET))
        let sock1 = makeSocketInfo(port: 57234, ipv4: inet_addr("127.0.0.1"))
        let sock2 = makeSocketInfo(port: 57235, ipv4: inet_addr("0.0.0.0"))
        let sock3 = makeSocketInfo(port: 57236, ipv4: inet_addr("127.0.0.2"))

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [desc1, desc2, desc3]),
            fdInfoRunner: makeFDInfoRunner([3: sock1, 4: sock2, 5: sock3])
        )

        let ports = try enumerator.listeningTCPPorts(for: liveHandle)
        XCTAssertEqual(ports, [57234])
    }

    func testIPv6ListenerIsNotReturned() throws {
        let desc = makeDescriptor(fd: 3, type: Int32(PROX_FDTYPE_SOCKET))
        let sock = makeSocketInfo(port: 57234, ipv4: inet_addr("127.0.0.1"), vflag: UInt8(INI_IPV6))

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [desc]),
            fdInfoRunner: makeFDInfoRunner([3: sock])
        )

        let ports = try enumerator.listeningTCPPorts(for: liveHandle)
        XCTAssertEqual(ports, [])
    }

    func testIgnoredListenersAreReportedOnce() throws {
        let observedOutcomes = ValueBox<[DarwinListeningPortEnumerator.ScanOutcome]>([])
        let desc1 = makeDescriptor(fd: 3, type: Int32(PROX_FDTYPE_SOCKET))
        let desc2 = makeDescriptor(fd: 4, type: Int32(PROX_FDTYPE_SOCKET))
        let desc3 = makeDescriptor(fd: 5, type: Int32(PROX_FDTYPE_SOCKET))
        let sock1 = makeSocketInfo(port: 57234, ipv4: inet_addr("127.0.0.1"))
        let sock2 = makeSocketInfo(port: 57235, ipv4: inet_addr("0.0.0.0"))
        let sock3 = makeSocketInfo(port: 57236, ipv4: inet_addr("127.0.0.2"))

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [desc1, desc2, desc3]),
            fdInfoRunner: makeFDInfoRunner([3: sock1, 4: sock2, 5: sock3]),
            observer: { _, outcome in
                observedOutcomes.value.append(outcome)
            }
        )

        _ = try enumerator.listeningTCPPorts(for: liveHandle)
        XCTAssertEqual(observedOutcomes.value, [.ignoredListeners(found: 1, ignored: 2)])
    }

    func testOnlyIgnoredListenersAreNotReportedAsNoSockets() throws {
        let observedOutcomes = ValueBox<[DarwinListeningPortEnumerator.ScanOutcome]>([])
        let desc = makeDescriptor(fd: 3, type: Int32(PROX_FDTYPE_SOCKET))
        let sock = makeSocketInfo(port: 57235, ipv4: inet_addr("0.0.0.0"))

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [desc]),
            fdInfoRunner: makeFDInfoRunner([3: sock]),
            observer: { _, outcome in
                observedOutcomes.value.append(outcome)
            }
        )

        _ = try enumerator.listeningTCPPorts(for: liveHandle)
        XCTAssertEqual(observedOutcomes.value, [.ignoredListeners(found: 0, ignored: 1)])
    }

    func testOutOfRangePortOnOtherAddressStillFails() throws {
        let desc = makeDescriptor(fd: 3, type: Int32(PROX_FDTYPE_SOCKET))
        let sock = makeSocketInfo(port: 0, ipv4: inet_addr("0.0.0.0"))

        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: AlwaysAliveProcessEnumerator(),
            fdListRunner: makeFDListRunner(records: [desc]),
            fdInfoRunner: makeFDInfoRunner([3: sock])
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: liveHandle)) { error in
            guard case .enumerationFailed(let message) = error as? ProcessInspectionError else {
                return XCTFail("expected enumerationFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("reported port 0"))
        }
    }

    func testRealListenersThroughRealEnumerator() throws {
        let sock4 = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock4 >= 0 else {
            return XCTFail("Failed to create IPv4 socket")
        }
        defer { Darwin.close(sock4) }

        var sin4 = sockaddr_in()
        sin4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin4.sin_family = sa_family_t(AF_INET)
        sin4.sin_port = 0
        sin4.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bind4 = withUnsafePointer(to: &sin4) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(sock4, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bind4 == 0, Darwin.listen(sock4, 5) == 0 else {
            return XCTFail("IPv4 bind/listen failed: \(errno)")
        }

        var assigned4 = sockaddr_in()
        var len4 = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &assigned4) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.getsockname(sock4, saPtr, &len4)
            }
        }
        let port4 = Int(UInt16(bigEndian: assigned4.sin_port))
        XCTAssertGreaterThan(port4, 0)

        let sock6 = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
        guard sock6 >= 0 else {
            return XCTFail("Failed to create IPv6 socket")
        }
        defer { Darwin.close(sock6) }

        var sin6 = sockaddr_in6()
        sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sin6.sin6_family = sa_family_t(AF_INET6)
        sin6.sin6_port = 0
        sin6.sin6_addr = in6addr_loopback
        let bind6 = withUnsafePointer(to: &sin6) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(sock6, saPtr, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bind6 == 0, Darwin.listen(sock6, 5) == 0 else {
            return XCTFail("IPv6 bind/listen failed: \(errno)")
        }

        var assigned6 = sockaddr_in6()
        var len6 = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &assigned6) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.getsockname(sock6, saPtr, &len6)
            }
        }
        let port6 = Int(UInt16(bigEndian: assigned6.sin6_port))
        XCTAssertGreaterThan(port6, 0)
        XCTAssertNotEqual(port4, port6, "Ephemeral ports for 127.0.0.1 and ::1 must differ for this assertion")

        let procEnum = DarwinProcessEnumerator()
        guard let currentHandle = try procEnum.currentProcessHandle() else {
            return XCTFail("Could not get current process handle")
        }

        let enumerator = DarwinListeningPortEnumerator(processEnumerator: procEnum)
        let ports = try enumerator.listeningTCPPorts(for: currentHandle)
        XCTAssertTrue(ports.contains(port4), "Must contain 127.0.0.1 port \(port4), got \(ports)")
        XCTAssertFalse(ports.contains(port6), "Must not contain ::1 port \(port6), got \(ports)")
    }

    func testHandleDyingWithChangedStartTimeThrowsAndCallsNoLibproc() throws {
        let callCounter = CallCounter()
        let enumerator = DarwinListeningPortEnumerator(
            processEnumerator: CustomProcessEnumerator { _ in false },
            fdListRunner: { _, _, _ in
                callCounter.increment()
                return DarwinListeningPortEnumerator.LibprocResult(returned: 0, err: 0)
            },
            fdInfoRunner: { _, _, _, _ in
                callCounter.increment()
                return DarwinListeningPortEnumerator.LibprocResult(returned: 0, err: 0)
            }
        )

        let staleHandle = ProcessHandle(
            pid: liveHandle.pid,
            startTime: liveHandle.startTime.addingTimeInterval(-1000),
            startTimeMicros: 1_699_999_000_000_000,
            executablePath: liveHandle.executablePath
        )

        XCTAssertThrowsError(try enumerator.listeningTCPPorts(for: staleHandle)) { error in
            guard case .processGone = error as? ProcessInspectionError else {
                return XCTFail("expected processGone, got \(error)")
            }
        }
        XCTAssertEqual(callCounter.value, 0, "Stale handle must not invoke libproc")
    }

    // MARK: - Step 8b: Live Comparison Case

    func testLivePortSetForAuthorisedPID() throws {
        guard let raw = ProcessInfo.processInfo.environment["ANTIGRAVITY_PID"], let pid = Int32(raw) else {
            throw XCTSkip("set ANTIGRAVITY_PID to run the authorised live comparison")
        }
        let processes = DarwinProcessEnumerator()
        guard let handle = try processes.processes(matchingExecutable: AntigravityUsageReader.defaultExecutablePath)
            .first(where: { $0.pid == pid }) else {
            return XCTFail("pid \(pid) is not a matching Antigravity process")
        }
        let ports = try DarwinListeningPortEnumerator(processEnumerator: processes).listeningTCPPorts(for: handle)
        print("NATIVE PORT SET: \(ports)")
    }
}
