import Darwin
import Foundation
import UsageBarDomain
import UsageBarProviders

enum TokenRootError: Error, Equatable, Sendable {
    case missing
    case unreadable(errno: Int32)
}

enum TokenLineError: Error, Equatable, Sendable {
    case malformed(line: Int, reason: String)
}

struct TokenFile: Hashable, Sendable {
    let url: URL
    let root: URL // the folder the walk started from; every open is relative to it
}

/// One walk's files and the generation of every folder it opened. Two listings are equal only when no folder changed
/// between them, which is how the ledger knows a Codex rename did not land during its reads (Codex C1, 13 Nov).
struct TokenListing: Equatable, Sendable {
    let files: [TokenFile]
    let folders: [String: FileGeneration]   // by path, from fstat before readdir
}

enum TokenFolder {
    static func regularFiles(in root: URL, recursive: Bool) throws -> [TokenFile] {
        try listing(in: root, recursive: recursive).files
    }

    static func listing(in root: URL, recursive: Bool) throws -> TokenListing {
        let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if rootFD < 0 {
            let err = errno
            if err == ENOENT {
                throw TokenRootError.missing
            }
            throw TokenRootError.unreadable(errno: err)
        }

        var collected: [TokenFile] = []
        var folders: [String: FileGeneration] = [:]
        try walk(dirFD: rootFD, dirURL: root, root: root, recursive: recursive, into: &collected, folders: &folders)
        collected.sort { $0.url.path < $1.url.path }
        return TokenListing(files: collected, folders: folders)
    }

    private static func walk(
        dirFD: Int32,
        dirURL: URL,
        root: URL,
        recursive: Bool,
        into collected: inout [TokenFile],
        folders: inout [String: FileGeneration]
    ) throws {
        // Before readdir, so a rename into or out of this folder after it is listed shows in the next listing.
        var st = stat()
        guard fstat(dirFD, &st) == 0 else {
            let err = errno
            _ = close(dirFD)
            throw TokenRootError.unreadable(errno: err)
        }
        folders[dirURL.path] = FileGeneration(st)
        guard let dir = fdopendir(dirFD) else {
            let err = errno
            _ = close(dirFD)
            throw TokenRootError.unreadable(errno: err)
        }
        defer { closedir(dir) }

        let currentFD = dirfd(dir)
        while true {
            errno = 0
            guard let entryPtr = readdir(dir) else {
                let err = errno
                if err != 0 {
                    throw TokenRootError.unreadable(errno: err)
                }
                break
            }

            var entry = entryPtr.pointee
            let name = withUnsafePointer(to: &entry.d_name) { ptr -> String in
                let cStr = UnsafeRawPointer(ptr).assumingMemoryBound(to: CChar.self)
                return String(cString: cStr)
            }
            if name == "." || name == ".." {
                continue
            }

            let entryType = Int32(entry.d_type)
            let isRegular: Bool
            let isDirectory: Bool

            if entryType == DT_REG {
                isRegular = true
                isDirectory = false
            } else if entryType == DT_DIR {
                isRegular = false
                isDirectory = true
            } else if entryType == DT_UNKNOWN {
                var st = stat()
                if fstatat(currentFD, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
                    let err = errno
                    if err == ENOENT {
                        continue
                    }
                    throw TokenRootError.unreadable(errno: err)
                }
                let kind = st.st_mode & S_IFMT
                isRegular = (kind == S_IFREG)
                isDirectory = (kind == S_IFDIR)
            } else {
                continue
            }

            if isRegular {
                let fileURL = dirURL.appendingPathComponent(name, isDirectory: false)
                collected.append(TokenFile(url: fileURL, root: root))
            } else if isDirectory && recursive {
                let subFD = openat(currentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if subFD < 0 {
                    let err = errno
                    if err == ENOENT || err == ENOTDIR || err == ELOOP {
                        continue
                    }
                    throw TokenRootError.unreadable(errno: err)
                }
                let subURL = dirURL.appendingPathComponent(name, isDirectory: true)
                try walk(dirFD: subFD, dirURL: subURL, root: root, recursive: true, into: &collected, folders: &folders)
            }
        }
    }

    static func parseValidatedJSONObject(lineData: Data, lineNumber: Int) throws -> [String: Any] {
        do {
            try CodexResetCreditsDecoder.validateDuplicateKeysAndStructure(lineData)
        } catch {
            throw TokenLineError.malformed(line: lineNumber, reason: String(describing: error))
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: lineData)
        } catch {
            throw TokenLineError.malformed(line: lineNumber, reason: String(describing: error))
        }
        guard let object = parsed as? [String: Any] else {
            throw TokenLineError.malformed(line: lineNumber, reason: "line is not a JSON object")
        }
        return object
    }

    static func wholeNumber(_ value: Any?, max: Int?) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        if CFNumberIsFloatType(number) { return nil }
        guard let intValue = number as? Int, intValue >= 0 else { return nil }
        if let max, intValue > max { return nil }
        return intValue
    }

    static func makeTimestampFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }
}
