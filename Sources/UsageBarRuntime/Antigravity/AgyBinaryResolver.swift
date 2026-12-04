import Foundation
import UsageBarDomain

/// Resolves the canonical URL of the `agy` binary in precedence order.
///
/// Order:
/// 1. Injected test path (if provided)
/// 2. `~/.local/bin/agy`
/// 3. `/opt/homebrew/bin/agy`
/// 4. `/usr/local/bin/agy`
///
/// Canonicalises the path and validates that the canonical target's basename is `agy`,
/// that it is a regular executable file, and that neither the binary nor its containing
/// directory is group- or world-writable.
public struct AgyBinaryResolver: Sendable {
    public static var defaultSearchPaths: [String] {
        [
            URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin/agy").path,
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy"
        ]
    }

    private let candidatePaths: [String]

    public init(injectedExecutablePath: String? = nil, searchPaths: [String]? = nil) {
        var paths: [String] = []
        if let injected = injectedExecutablePath {
            paths.append(injected)
        }
        paths.append(contentsOf: searchPaths ?? AgyBinaryResolver.defaultSearchPaths)
        self.candidatePaths = paths
    }

    public func resolve() throws -> URL {
        for candidatePath in candidatePaths {
            guard FileManager.default.fileExists(atPath: candidatePath) else {
                continue
            }

            // First hit wins (Decision 3): if an executable exists at a higher-priority
            // search path, it must satisfy all security and validation criteria. If it fails,
            // we fail immediately rather than falling through to a lower-priority candidate,
            // which prevents shadowing attacks or accidental execution of unintended binaries.
            let candidateURL = URL(fileURLWithPath: candidatePath)
            let canonical = candidateURL.resolvingSymlinksInPath()

            guard canonical.lastPathComponent == "agy" else {
                throw ReadFailure.unavailable(.providerBinaryMissing)
            }

            var binaryStat = stat()
            guard stat(canonical.path, &binaryStat) == 0 else {
                throw ReadFailure.unavailable(.providerBinaryMissing)
            }

            // Ensure it is a regular file
            guard (binaryStat.st_mode & S_IFMT) == S_IFREG else {
                throw ReadFailure.unavailable(.providerBinaryMissing)
            }

            // Ensure executable by current user
            guard access(canonical.path, X_OK) == 0 else {
                throw ReadFailure.unavailable(.providerBinaryMissing)
            }

            // Ensure binary is not group- or world-writable
            guard (binaryStat.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
                throw ReadFailure.unavailable(.providerBinaryMissing)
            }

            // Ensure containing directory is not group- or world-writable
            let dirPath = canonical.deletingLastPathComponent().path
            var dirStat = stat()
            guard stat(dirPath, &dirStat) == 0 else {
                throw ReadFailure.unavailable(.providerBinaryMissing)
            }
            guard (dirStat.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
                throw ReadFailure.unavailable(.providerBinaryMissing)
            }

            return canonical
        }

        throw ReadFailure.unavailable(.providerBinaryMissing)
    }
}
