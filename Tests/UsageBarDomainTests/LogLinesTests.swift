import CZstd
import Darwin
import Foundation
import XCTest
@testable import UsageBarDomain
@testable import UsageBarRuntime

final class LogLinesTests: XCTestCase {
    private enum SentinelError: Error, Equatable {
        case stopAtTwo
    }

    private var fixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/tokens")
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LogLinesTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func readZstdFixtureLines(
        _ name: String,
        maxDecodedBytes: Int = LogLines.maxDecodedBytes
    ) throws -> [Data] {
        var lines: [Data] = []
        let url = fixturesDir.appendingPathComponent(name)
        try LogLines.forEach(zstdFile: url, under: fixturesDir, maxDecodedBytes: maxDecodedBytes) { line in
            lines.append(line)
        }
        return lines
    }

    func testPlainFilePassesCompleteLinesAndHoldsBackUnterminatedLast() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("sample.jsonl")
        try Data("a\nb\nc".utf8).write(to: file)

        var lines: [String] = []
        try LogLines.forEach(plainFile: file, under: root) { data in
            lines.append(String(decoding: data, as: UTF8.self))
        }
        XCTAssertEqual(lines, ["a", "b"])
    }

    func testPlainLineLongerThanReadChunk() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("big.jsonl")
        let byteCount = 3 * 1024 * 1024
        var payload = Data(repeating: UInt8(ascii: "x"), count: byteCount)
        payload.append(UInt8(ascii: "\n"))
        try payload.write(to: file)

        var lines: [Data] = []
        try LogLines.forEach(plainFile: file, under: root) { data in
            lines.append(data)
        }
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].count, byteCount)
        XCTAssertTrue(lines[0].allSatisfy { $0 == UInt8(ascii: "x") })
    }

    func testPlainSymlinkIsRefused() throws {
        let root = try makeTempDir()
        let real = root.appendingPathComponent("real.jsonl")
        try Data("a\n".utf8).write(to: real)
        let link = root.appendingPathComponent("link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        XCTAssertThrowsError(try LogLines.forEach(plainFile: link, under: root) { _ in }) { error in
            XCTAssertEqual(error as? LogLineError, .open(errno: ELOOP))
        }
    }

    func testPlainFolderIsRefused() throws {
        let root = try makeTempDir()
        let folder = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        XCTAssertThrowsError(try LogLines.forEach(plainFile: folder, under: root) { _ in }) { error in
            XCTAssertEqual(error as? LogLineError, .notRegularFile)
        }
    }

    func testLinkedAncestorIsRefused() throws {
        let sandbox = try makeTempDir()
        let root = sandbox.appendingPathComponent("root")
        let outsideA = sandbox.appendingPathComponent("outside/a")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideA, withIntermediateDirectories: true)
        try Data("x\n".utf8).write(to: outsideA.appendingPathComponent("f.jsonl"))

        let linkedB = root.appendingPathComponent("b")
        try FileManager.default.createSymbolicLink(at: linkedB, withDestinationURL: outsideA)
        let target = linkedB.appendingPathComponent("f.jsonl")

        XCTAssertThrowsError(try LogLines.forEach(plainFile: target, under: root) { _ in }) { error in
            XCTAssertEqual(error as? LogLineError, .open(errno: ELOOP))
        }
    }

    func testSwappedAncestorIsRefused() throws {
        let sandbox = try makeTempDir()
        let root = sandbox.appendingPathComponent("root")
        let insideA = root.appendingPathComponent("a")
        let outsideA = sandbox.appendingPathComponent("outside/a")
        try FileManager.default.createDirectory(at: insideA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideA, withIntermediateDirectories: true)

        let target = insideA.appendingPathComponent("f.jsonl")
        try Data("inside\n".utf8).write(to: target)
        try Data("outside\n".utf8).write(to: outsideA.appendingPathComponent("f.jsonl"))

        // Rename root/a away and swap a symlink to outside/a in its place.
        try FileManager.default.moveItem(at: insideA, to: root.appendingPathComponent("a-moved"))
        try FileManager.default.createSymbolicLink(at: insideA, withDestinationURL: outsideA)

        XCTAssertThrowsError(try LogLines.forEach(plainFile: target, under: root) { _ in }) { error in
            XCTAssertEqual(error as? LogLineError, .open(errno: ELOOP))
        }
    }

    func testPlainFIFOIsRefusedWithoutWaiting() throws {
        let root = try makeTempDir()
        let fifo = root.appendingPathComponent("pipe.jsonl")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)

        let start = Date()
        XCTAssertThrowsError(try LogLines.forEach(plainFile: fifo, under: root) { _ in }) { error in
            XCTAssertEqual(error as? LogLineError, .notRegularFile)
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 1.0)
    }

    func testZstdDecodesLines() throws {
        let lines = try readZstdFixtureLines("lines.jsonl.zst")
        XCTAssertEqual(lines.map { String(decoding: $0, as: UTF8.self) }, ["a", "b", "c"])
    }

    func testZstdTwoFramesInOrder() throws {
        let lines = try readZstdFixtureLines("two-frames.jsonl.zst")
        XCTAssertEqual(lines.map { String(decoding: $0, as: UTF8.self) }, ["a", "b"])
    }

    func testZstdUnterminatedLastLineHeldBack() throws {
        let lines = try readZstdFixtureLines("unterminated.jsonl.zst")
        XCTAssertEqual(lines.map { String(decoding: $0, as: UTF8.self) }, ["a"])
    }

    func testZstdTruncatedThrows() throws {
        XCTAssertThrowsError(try readZstdFixtureLines("truncated.jsonl.zst")) { error in
            XCTAssertEqual(error as? LogLineError, .zstdTruncated)
        }
    }

    func testZstdEmptyFileThrowsTruncated() throws {
        let root = try makeTempDir()
        let empty = root.appendingPathComponent("empty.jsonl.zst")
        try Data().write(to: empty)

        XCTAssertThrowsError(try LogLines.forEach(zstdFile: empty, under: root) { _ in }) { error in
            XCTAssertEqual(error as? LogLineError, .zstdTruncated)
        }
    }

    func testZstdBadMagicThrowsItsCode() throws {
        XCTAssertThrowsError(try readZstdFixtureLines("bad-magic.jsonl.zst")) { error in
            XCTAssertEqual(error as? LogLineError, .zstd(code: 10))
        }
    }

    func testZstdWindowOverLimitThrowsItsCode() throws {
        XCTAssertThrowsError(try readZstdFixtureLines("window-24.jsonl.zst")) { error in
            XCTAssertEqual(error as? LogLineError, .zstd(code: 16))
        }
    }

    func testZstdOutputLimit() throws {
        XCTAssertThrowsError(try readZstdFixtureLines("lines.jsonl.zst", maxDecodedBytes: 4)) { error in
            XCTAssertEqual(error as? LogLineError, .zstdOutputLimit(bytes: 4))
        }
    }

    func testZstdLongLineAcrossOutputBuffers() throws {
        let lines = try readZstdFixtureLines("long-line.jsonl.zst")
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].count, 1_048_576)
        XCTAssertTrue(lines[0].allSatisfy { $0 == UInt8(ascii: "x") })
    }

    /// A file that decodes to an exact multiple of the output buffer read as truncated (Lead, 13 Nov). The loop called
    /// zstd once more after the frame had ended, and that call's hint for the next frame replaced the 0 that marks it
    /// complete.
    func testZstdOutputFillingTheBufferExactlyIsComplete() throws {
        let lines = try readZstdFixtureLines("exact-buffer.jsonl.zst")
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].count + 1, ZSTD_DStreamOutSize())

        let twoFrames = try readZstdFixtureLines("exact-buffer-two-frames.jsonl.zst")
        XCTAssertEqual(twoFrames.map(\.count), [1, ZSTD_DStreamOutSize() - 1])
    }

    func testZstdSymlinkIsRefused() throws {
        let root = try makeTempDir()
        let link = root.appendingPathComponent("link.jsonl.zst")
        let fixture = fixturesDir.appendingPathComponent("lines.jsonl.zst")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture)

        XCTAssertThrowsError(try LogLines.forEach(zstdFile: link, under: root) { _ in }) { error in
            XCTAssertEqual(error as? LogLineError, .open(errno: ELOOP))
        }
    }

    func testBodyErrorPropagates() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("three.jsonl")
        try Data("one\ntwo\nthree\n".utf8).write(to: file)

        var seen: [String] = []
        XCTAssertThrowsError(try LogLines.forEach(plainFile: file, under: root) { data in
            seen.append(String(decoding: data, as: UTF8.self))
            if seen.count == 2 {
                throw SentinelError.stopAtTwo
            }
        }) { error in
            XCTAssertEqual(error as? SentinelError, .stopAtTwo)
        }
        XCTAssertEqual(seen, ["one", "two"])
    }
}
