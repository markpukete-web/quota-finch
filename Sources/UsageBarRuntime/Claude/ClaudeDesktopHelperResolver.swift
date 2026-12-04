import Darwin
import Foundation
import Security
import UsageBarDomain

public protocol ClaudeDesktopHelperResolving: Sendable {
    func resolveHelperExecutable() throws -> URL
}

/// Threat boundary: normal install/build does not replace the running bundle during a read. Same-user
/// active malicious bundle replacement between verification and spawn is not prevented by a path check;
/// do not claim race-proof code pinning. Other-user writable components are rejected. A stronger adversary
/// would require a distinct platform execution/installation contract, not a false fileExists guarantee.
public final class ClaudeDesktopHelperResolver: ClaudeDesktopHelperResolving, Sendable {
    public typealias StaticCodeVerifier = @Sendable (URL) -> Bool
    public typealias LstatFn = @Sendable (String, UnsafeMutablePointer<stat>) -> Int32

    private let bundleURL: URL
    private let lstatFn: LstatFn
    private let codeVerifier: StaticCodeVerifier?

    public init(
        lstatFn: @escaping LstatFn = { path, buf in lstat(path, buf) },
        codeVerifier: StaticCodeVerifier? = nil
    ) {
        self.bundleURL = Bundle.main.bundleURL
        self.lstatFn = lstatFn
        self.codeVerifier = codeVerifier
    }

    /// Internal initializer for testing with arbitrary bundle locations.
    /// Exposing a bundleURL override publicly would widen the API to allow arbitrary executable
    /// paths, violating capability bounding (ForbiddenOperationTests.swift:257).
    init(
        bundleURL: URL,
        lstatFn: @escaping LstatFn = { path, buf in lstat(path, buf) },
        codeVerifier: StaticCodeVerifier? = nil
    ) {
        self.bundleURL = bundleURL
        self.lstatFn = lstatFn
        self.codeVerifier = codeVerifier
    }

    public func resolveHelperExecutable() throws -> URL {
        let expectedRelativePath = "Contents/Helpers/ClaudeDesktopHelper.app/Contents/MacOS/claude-desktop-helper"
        let helperURL = bundleURL.appendingPathComponent(expectedRelativePath).standardizedFileURL

        // 1. Existence and regular executable checks via lstat
        var helperStat = stat()
        guard lstatFn(helperURL.path, &helperStat) == 0 else {
            if errno == ENOENT {
                throw ReadFailure.unavailable(.providerBinaryMissing)
            } else {
                throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_path_stat"))
            }
        }

        // Canonical containment check: canonical path resolution failure is a rejection,
        // never a silent fallback to the raw unverified path.
        guard let bundleCanonical = (try? bundleURL.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath,
              let helperCanonical = (try? helperURL.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_path_outside_bundle"))
        }
        let normalizedBundlePrefix = bundleCanonical.hasSuffix("/") ? bundleCanonical : bundleCanonical + "/"
        guard helperCanonical.hasPrefix(normalizedBundlePrefix) else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_path_outside_bundle"))
        }

        // Regular file
        guard (helperStat.st_mode & S_IFMT) == S_IFREG else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_path_not_regular"))
        }

        // Executable permissions
        guard (helperStat.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH)) != 0 else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_path_not_executable"))
        }

        // Owner: must match current user
        guard helperStat.st_uid == getuid() else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_path_owner"))
        }

        // Permissions: no group-writable or other-writable bits
        guard (helperStat.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_path_writable"))
        }

        // 2. Ancestor directory validation: bundle root and intermediate components
        // Owner check is kept on the leaf only (bundle root ownership can legitimately differ under /Applications, e.g. root or admin).
        var rootStat = stat()
        guard lstatFn(bundleURL.path, &rootStat) == 0 else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_path_stat"))
        }
        if (rootStat.st_mode & S_IFMT) == S_IFLNK {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_path_symlink"))
        }
        guard (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_path_ancestor_not_directory"))
        }
        guard (rootStat.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_path_ancestor_writable"))
        }

        let pathComponents = expectedRelativePath.split(separator: "/")
        var currentURL = bundleURL
        for (index, component) in pathComponents.enumerated() {
            currentURL = currentURL.appendingPathComponent(String(component))
            var compStat = stat()
            guard lstatFn(currentURL.path, &compStat) == 0 else {
                throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_path_stat"))
            }
            if (compStat.st_mode & S_IFMT) == S_IFLNK {
                throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_path_symlink"))
            }
            let isLeaf = (index == pathComponents.count - 1)
            if !isLeaf {
                guard (compStat.st_mode & S_IFMT) == S_IFDIR else {
                    throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_path_ancestor_not_directory"))
                }
                guard (compStat.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
                    throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_path_ancestor_writable"))
                }
            }
        }

        // 3. Code verification
        if let verifier = codeVerifier {
            guard verifier(helperURL) else {
                throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_identity_invalid"))
            }
        } else {
            try Self.verifyStaticCodeNative(helperURL: helperURL)
        }

        return helperURL
    }

    // Each native failure site throws its own fixed token. Seven distinct causes were collapsing
    // into one `identity_invalid` (Codex round-3 confirmation, 2026-09-14), which would have left
    // the packaged-launch gate unable to tell a tampered outer app from a tampered helper or a
    // signing-API failure. Tokens are a closed vocabulary; no API status or string is interpolated.
    private static func verifyStaticCodeNative(helperURL: URL) throws {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(helperURL as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_identity_helper_static_code"))
        }

        var runningCode: SecCode?
        guard SecCodeCopySelf([], &runningCode) == errSecSuccess,
              let running = runningCode else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_identity_outer_self"))
        }

        // Validate the running outer application's code signature before reading signing
        // information or copying its designated requirement (SecCode.h:315–318: copying a
        // designated requirement does not validate its argument).
        guard SecCodeCheckValidity(running, [], nil) == errSecSuccess else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_identity_outer_invalid"))
        }

        var runningStaticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(running, [], &runningStaticCode) == errSecSuccess,
              let staticRunning = runningStaticCode else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_identity_outer_static_code"))
        }

        // Require a non-ad-hoc valid outer identity (plan :185).
        // An ad-hoc signed outer bundle cannot provide an authentic designated requirement chain.
        var signingInfoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticRunning, [], &signingInfoCF) == errSecSuccess,
              let signingInfo = signingInfoCF as? [String: Any],
              let flags = signingInfo[kSecCodeInfoFlags as String] as? UInt32,
              (flags & SecCodeSignatureFlags.adhoc.rawValue) == 0 else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_identity_outer_adhoc_or_unsigned"))
        }

        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticRunning, [], &requirement) == errSecSuccess,
              let req = requirement else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_identity_outer_requirement"))
        }

        // Verify nested static code strictly against the running app's designated requirement (plan :183).
        let status = SecStaticCodeCheckValidityWithErrors(code, SecCSFlags(rawValue: kSecCSStrictValidate), req, nil)
        guard status == errSecSuccess else {
            throw ReadFailure.unavailable(.providerSpawnFailed("claude_desktop_helper_identity_helper_invalid"))
        }
    }
}
