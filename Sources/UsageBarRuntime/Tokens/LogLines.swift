import CZstd
import Darwin
import Foundation

public enum LogLineError: Error, Equatable, Sendable {
    case open(errno: Int32)          // open or openat failed; ELOOP means a link below the root
    case notRegularFile              // fstat says folder, device or other
    case read(errno: Int32)
    case zstd(code: Int)             // ZSTD_getErrorCode(result).rawValue; this build strips the names
    case zstdTruncated               // input ended inside a frame, or held no frame
    case zstdOutputLimit(bytes: Int) // decoded output passed maxDecodedBytes; carries that cap
    case zstdContext                 // ZSTD_createDCtx returned NULL
    case zstdParameter(code: Int)    // ZSTD_DCtx_setParameter failed; its error code
}

enum LogLines {
    // 1 GiB cap: the largest decompressed Codex session file measured is 405 MB (shape-codex11.txt, 13 Nov).
    static let maxDecodedBytes: Int = 1 << 30
    // 8 MiB window limit: every one of the 894 frames measured needs a window of 2 MiB or less (shape-codex11-single.txt, 13 Nov).
    static let maxWindowLog: Int32 = 23

    private static let plainChunkSize = 1 << 20

    static func forEach(plainFile url: URL, under root: URL, _ body: (Data) throws -> Void) throws {
        let fd = try openVerifiedRegularFile(url, under: root)
        defer { _ = close(fd) }

        var buffer = [UInt8](repeating: 0, count: plainChunkSize)
        let accumulator = LineAccumulator()
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                read(fd, rawBuf.baseAddress, plainChunkSize)
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw LogLineError.read(errno: errno)
            }
            if bytesRead == 0 { break }
            try buffer.withUnsafeBufferPointer { ptr in
                try accumulator.feed(UnsafeBufferPointer(start: ptr.baseAddress, count: bytesRead), body: body)
            }
        }
    }

    static func forEach(
        zstdFile url: URL,
        under root: URL,
        maxDecodedBytes: Int = LogLines.maxDecodedBytes,
        _ body: (Data) throws -> Void
    ) throws {
        let fd = try openVerifiedRegularFile(url, under: root)
        defer { _ = close(fd) }

        guard let dctx = ZSTD_createDCtx() else {
            throw LogLineError.zstdContext
        }
        defer { ZSTD_freeDCtx(dctx) }

        let paramResult = ZSTD_DCtx_setParameter(dctx, ZSTD_d_windowLogMax, maxWindowLog)
        if ZSTD_isError(paramResult) != 0 {
            throw LogLineError.zstdParameter(code: Int(ZSTD_getErrorCode(paramResult).rawValue))
        }

        let inSize = ZSTD_DStreamInSize()
        let outSize = ZSTD_DStreamOutSize()
        var inBuf = [UInt8](repeating: 0, count: inSize)
        var outBuf = [UInt8](repeating: 0, count: outSize)
        let accumulator = LineAccumulator()

        var totalInputBytes = 0
        var totalDecodedBytes = 0
        var lastResult = 0

        while true {
            let bytesRead = inBuf.withUnsafeMutableBytes { rawBuf -> Int in
                read(fd, rawBuf.baseAddress, inSize)
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw LogLineError.read(errno: errno)
            }
            if bytesRead == 0 { break }
            totalInputBytes += bytesRead

            try inBuf.withUnsafeBufferPointer { inPtr in
                var input = ZSTD_inBuffer(src: inPtr.baseAddress, size: bytesRead, pos: 0)
                while true {
                    var produced = 0
                    var result = 0
                    outBuf.withUnsafeMutableBufferPointer { outPtr in
                        var output = ZSTD_outBuffer(dst: outPtr.baseAddress, size: outSize, pos: 0)
                        result = ZSTD_decompressStream(dctx, &output, &input)
                        produced = output.pos
                    }
                    if ZSTD_isError(result) != 0 {
                        throw LogLineError.zstd(code: Int(ZSTD_getErrorCode(result).rawValue))
                    }
                    lastResult = result
                    if produced > 0 {
                        let (nextTotal, overflow) = totalDecodedBytes.addingReportingOverflow(produced)
                        if overflow || nextTotal > maxDecodedBytes {
                            throw LogLineError.zstdOutputLimit(bytes: maxDecodedBytes)
                        }
                        totalDecodedBytes = nextTotal
                        try outBuf.withUnsafeBufferPointer { outPtr in
                            try accumulator.feed(
                                UnsafeBufferPointer(start: outPtr.baseAddress, count: produced),
                                body: body
                            )
                        }
                    }
                    // A full buffer can hide output still inside zstd, so call again (zstd.h:895-899). Not after a
                    // frame has ended (0): that call returns the next frame's header hint, and a file decoding to an
                    // exact multiple of outSize then read as truncated (Lead, 13 Nov).
                    if input.pos >= input.size && (produced < outSize || result == 0) {
                        break
                    }
                }
            }
        }

        guard totalInputBytes > 0 && lastResult == 0 else {
            throw LogLineError.zstdTruncated
        }
    }

    private static func openVerifiedRegularFile(_ url: URL, under root: URL) throws -> Int32 {
        let rootPath = root.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        precondition(url.path.hasPrefix(prefix), "URL \(url.path) must start with \(prefix)")
        let relativePath = String(url.path.dropFirst(prefix.count))
        precondition(!relativePath.isEmpty, "Relative path must not be empty")

        // The root itself must be a real folder: a linked root fails with ENOTDIR (Lead, 13 Nov).
        let rootFD = open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else {
            throw LogLineError.open(errno: errno)
        }
        defer { _ = close(rootFD) }

        // O_NOFOLLOW_ANY: no link anywhere below the root is followed, so a folder swapped for a link after it was
        // listed cannot lead the read outside the root. It fails with ELOOP (Codex R3, measured 13 Nov).
        // O_NONBLOCK: a FIFO swapped in for the file would block this open before fstat could refuse it (Codex F8).
        let fd = openat(rootFD, relativePath, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw LogLineError.open(errno: errno)
        }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            _ = close(fd)
            throw LogLineError.open(errno: err)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            _ = close(fd)
            throw LogLineError.notRegularFile
        }
        return fd
    }
}

private final class LineAccumulator {
    // A line that crosses a chunk is built in [UInt8], not Data. A Data grown by append kept its memory after it was
    // freed: fifty 20 MB lines left 984 MiB resident, against 96 MiB this way, and Mark's Codex logs hold 67 lines
    // over 8 MiB (CHECKPOINT-TIMING.md, 13 Nov).
    private var carry: [UInt8] = []

    func feed(_ bytes: UnsafeBufferPointer<UInt8>, body: (Data) throws -> Void) throws {
        var start = 0
        let count = bytes.count
        while start < count {
            if let nlOffset = bytes[start..<count].firstIndex(of: 0x0A) {
                if carry.isEmpty {
                    try body(Data(bytes[start..<nlOffset]))
                } else {
                    carry.append(contentsOf: bytes[start..<nlOffset])
                    let line = Data(carry)
                    carry.removeAll(keepingCapacity: true)
                    try body(line)
                }
                start = nlOffset + 1
            } else {
                carry.append(contentsOf: bytes[start..<count])
                break
            }
        }
    }
}
