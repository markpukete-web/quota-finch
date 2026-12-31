import XCTest

/// The third level of the spec's capability enforcement (§2). The module split
/// stops Providers importing Runtime; it does not stop an adapter importing
/// Foundation and constructing a Process itself, and a protocol-shaped
/// capability is not a language boundary.
///
/// Not a sandbox against malicious code. It turns construction discipline into a
/// reviewable, locally enforced boundary — which is what a personal tool needs
/// and all it can honestly claim.
final class ForbiddenOperationTests: XCTestCase {
    /// All three new targets, Runtime included. "Runtime holds the concrete
    /// capabilities" must never come to mean "anything in Runtime is allowed":
    /// an inference endpoint or a stray process launch added to a Runtime file
    /// would otherwise pass unnoticed.
    ///
    /// `Sources/UsageBarCore` is deliberately absent. It is the old Claude-only
    /// implementation, it genuinely calls SecItemUpdate, and it joins the scan in
    /// the plan that deletes it.
    private let scanRoots = [
        "Sources/UsageBarDomain",
        "Sources/UsageBarProviders",
        "Sources/UsageBarRuntime",
        "Sources/UsageBarClaudeDesktopHelperSupport",
        "Sources/claude-desktop-helper",
    ]

    /// Exact file path within the repository → the tokens permitted in that one
    /// file. Empty today. Every future entry is a deliberate, reviewable decision
    /// about one file, never a blanket directory exemption.
    public static let defaultAllowances: [String: Set<String>] = [
        "Sources/UsageBarDomain/CredentialFingerprint.swift": [#"\.reveal\s*\("#],
        "Sources/UsageBarRuntime/FileProviderStateStore.swift": [#"\bSecureFileStore\."#],
        "Sources/UsageBarRuntime/FileSnapshotCache.swift": [#"\bSecureFileStore\."#],
        "Sources/UsageBarRuntime/Claude/KeychainReadOnlyCredentialSource.swift": [
            #"\bSecItemCopyMatching\b"#,
        ],
        "Sources/UsageBarRuntime/Claude/SecurityCLICredentialSource.swift": [
            #"\bposix_spawn"#,
        ],
        "Sources/UsageBarRuntime/Claude/ClaudeUsageHTTPClient.swift": [
            #"\.reveal\s*\("#,
        ],
        "Sources/UsageBarRuntime/Composition/ProductionGraph.swift": [
            #"\bFileProviderStateStore\s*\("#,
            #"\bFileSnapshotCache\s*\("#,
            #"\bDarwinProcessEnumerator\s*\("#,
            #"\bDarwinListeningPortEnumerator\s*\("#,
            #"\bAntigravityLoopbackHTTPClient\s*\("#,
            #"\bAgyProcessLauncher\s*\("#,
            #"\bAgyChildOwnershipStore\s*\("#,
        ],
        "Sources/UsageBarRuntime/Antigravity/AgyProcessLauncher.swift": [
            #"\bProcess\s*\("#,
            #"\.reveal\s*\("#,
        ],
        "Sources/UsageBarRuntime/Antigravity/AgyChildOwnershipStore.swift": [
            #"\bSecureFileStore\."#,
        ],
        "Sources/UsageBarRuntime/Diagnostics/RuntimeLogSink.swift": [#"\bSecureFileStore\."#],
        // The reset notification's one System Settings link. `main.swift` builds this object (plan
        // 2026-12-12-reset-notification.md, step 7).
        "Sources/UsageBarRuntime/UI/LimitNotifications.swift": [
            #"\bNSWorkspace\b(?!\s*\.\s*(?:shared\s*\.\s*notificationCenter|didWakeNotification|willSleepNotification)\b)"#,
        ],
        // The About window's link buttons, "Source on GitHub" and "markma.dev", which share one browser open (plans
        // 2026-12-12-about-window.md, Task 2, and 2026-12-31-about-portfolio-link.md). The allowance covers every
        // NSWorkspace match in the file, so testAboutViewContainsExactlyOneWorkspaceOpen holds it to the one.
        "Sources/UsageBarRuntime/UI/AboutView.swift": [
            #"\bNSWorkspace\b(?!\s*\.\s*(?:shared\s*\.\s*notificationCenter|didWakeNotification|willSleepNotification)\b)"#,
        ],
        "Sources/UsageBarRuntime/FileUsageSampleLog.swift": [
            // Sample recording prepares the directory and hardens file permissions via SecureFileStore
            #"\bSecureFileStore\."#,
        ],
        "Sources/UsageBarRuntime/ProviderSwitchLog.swift": [
            // The on/off record for History (v1.3 Settings, 6 Nov 2026) appends through the same hardened path
            #"\bSecureFileStore\."#,
        ],
        "Sources/UsageBarRuntime/Antigravity/DarwinProcessEnumerator.swift": [
            #"\bproc_listallpids\b"#,
            #"\bproc_pidpath\b"#,
            #"\bproc_pidinfo\b"#,
            #"\bsysctl\s*\("#,
        ],
        "Sources/UsageBarRuntime/Antigravity/DarwinListeningPortEnumerator.swift": [
            #"\bproc_pidinfo\b"#,
            #"\bproc_pidfdinfo\b"#,
        ],
        "Sources/UsageBarRuntime/Antigravity/AntigravityLoopbackHTTPClient.swift": [
            #"\bURLSession\s*\("#,
            #"\bURLCredential\s*\(\s*trust:"#,
            #"\.reveal\s*\("#,
        ],
        "Sources/UsageBarRuntime/Codex/CodexUsageHTTPClient.swift": [
            #"\.reveal\s*\("#,
        ],
        "Sources/UsageBarRuntime/HTTP/UsageHTTPTransportMechanics.swift": [
            #"\bURLSession\s*\("#,
        ],
        "Sources/UsageBarClaudeDesktopHelperSupport/ClaudeDesktopAccessCore.swift": [
            #"\bSecItemCopyMatching\b"#,
        ],
        "Sources/UsageBarClaudeDesktopHelperSupport/ClaudeDesktopCollectionOrchestrator.swift": [
            #"\.reveal\s*\("#,
        ],
    ]

    /// Regexes, not literal substrings. `URLSession.shared` alone would miss
    /// `URLSession(configuration:)`, and `"Process("` would miss `Process (`.
    ///
    /// `\bProcess\s*\(` does NOT match our own `ProcessHandle(` — the character
    /// after "Process" is "H", not whitespace or a parenthesis.
    public static let defaultForbidden: [String] = [
        #"\bProcess\s*\("#,
        #"\bProcess\s*\."#,
        #"\bNSTask\b"#,
        #"\bposix_spawn"#,
        #"\bNSWorkspace\b(?!\s*\.\s*(?:shared\s*\.\s*notificationCenter|didWakeNotification|willSleepNotification)\b)"#,
        #"\bURLSession\s*\("#,
        #"URLSession\.shared"#,
        #"\bSecItemUpdate\b"#,
        #"\bSecItemAdd\b"#,
        #"\bSecItemDelete\b"#,
        #"/v1/oauth/token"#,
        #"/v1/messages"#,
        // Added in Plan 2, now that these types exist. A file must reach storage
        // through an injected capability, never by constructing a runtime
        // implementation itself.
        #"\bFileProviderStateStore\s*\("#,
        #"\bFileSnapshotCache\s*\("#,
        #"\bSecureFileStore\."#,
        #"\bSecItemCopyMatching\b"#,
        #"\brefreshToken\b"#,
        // Added in Plan 6 Task 2: libproc and sysctl primitives allowed only in DarwinProcessEnumerator
        #"\bproc_listallpids\b"#,
        #"\bproc_pidpath\b"#,
        #"\bproc_pidinfo\b"#,
        #"\bproc_pidfdinfo\b"#,
        #"\bsysctl\s*\("#,
        // Added in Plan 6 Task 4 & 5: Antigravity runtime constructors allowed only in ProductionGraph
        #"\bDarwinProcessEnumerator\s*\("#,
        #"\bDarwinListeningPortEnumerator\s*\("#,
        #"\bURLCredential\s*\(\s*trust:"#,
        #"\bAntigravityLoopbackHTTPClient\s*\("#,
        #"\bAgyProcessLauncher\s*\("#,
        #"\bAgyChildOwnershipStore\s*\("#,
        // Secret unwrapping permitted only at cryptographic fingerprinting or concrete HTTP client headers, and the agy launcher's single nonce extraction (AgyProcessLauncher.swift)
        #"\.reveal\s*\("#,
    ]

    public static func findViolations(
        sources: [String: String],
        allowances: [String: Set<String>],
        forbidden: [String]
    ) -> [String] {
        var violations: [String] = []
        for (relative, source) in sources {
            let permitted = allowances[relative] ?? []
            for pattern in forbidden where !permitted.contains(pattern) {
                if source.range(of: pattern, options: .regularExpression) != nil {
                    violations.append("\(relative): \(pattern)")
                }
            }
        }
        return violations
    }

    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/UsageBarDomainTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repository root
    }

    private func relativePath(of url: URL) -> String {
        // 23 Sep 2026: URL.standardizedFileURL strips /private on Darwin for existing paths (/private/tmp -> /tmp)
        // but leaves non-existent paths (e.g. synthetic test URLs) with /private prefix intact. Normalizing both paths
        // by stripping /private ensures prefix comparison works when repo root is under /private/tmp.
        func normalize(_ p: String) -> String {
            p.hasPrefix("/private/") ? String(p.dropFirst("/private".count)) : p
        }
        let repoPath = normalize(repositoryRoot.standardizedFileURL.path)
        let filePath = normalize(url.standardizedFileURL.path)
        if filePath.hasPrefix(repoPath) {
            let relative = String(filePath.dropFirst(repoPath.count))
            return relative.hasPrefix("/") ? String(relative.dropFirst()) : relative
        }
        return url.lastPathComponent
    }

    private func swiftFiles(under root: String) throws -> [URL] {
        let base = repositoryRoot.appendingPathComponent(root)
        guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else {
            return []
        }
        return walker.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }

    func testNoForbiddenOperationOutsideItsAllowance() throws {
        var sources: [String: String] = [:]

        for root in scanRoots {
            for url in try swiftFiles(under: root) {
                let relative = relativePath(of: url)
                sources[relative] = try String(contentsOf: url, encoding: .utf8)
            }
        }

        let violations = ForbiddenOperationTests.findViolations(
            sources: sources,
            allowances: ForbiddenOperationTests.defaultAllowances,
            forbidden: ForbiddenOperationTests.defaultForbidden
        )

        XCTAssertEqual(
            violations.sorted(), [],
            """
            Forbidden operation found. These may appear only in a file with an \
            explicit entry in `allowances`, constructed by the composition root. \
            If a capability genuinely needs one, put it in UsageBarRuntime behind \
            a narrow protocol and add that one file to `allowances` — do not widen \
            the token list and do not exempt a directory.
            """
        )
    }

    func testRelativePathPreservesNestedSubdirectories() {
        let nested = repositoryRoot.appendingPathComponent("Sources/UsageBarRuntime/Nested/Dir/Foo.swift")
        XCTAssertEqual(relativePath(of: nested), "Sources/UsageBarRuntime/Nested/Dir/Foo.swift")
    }

    func testAntigravityClientContainsExactlyOneSecretRevealAtHeaderAssignment() throws {
        let clientFile = repositoryRoot.appendingPathComponent("Sources/UsageBarRuntime/Antigravity/AntigravityLoopbackHTTPClient.swift")
        let content = try String(contentsOf: clientFile, encoding: .utf8)

        let pattern = #"\.reveal\s*\("#
        let regex = try NSRegularExpression(pattern: pattern)
        let matches = regex.matches(in: content, range: NSRange(content.startIndex..., in: content))

        XCTAssertEqual(matches.count, 1, "AntigravityLoopbackHTTPClient must contain exactly one .reveal() invocation")
        guard let firstMatch = matches.first,
              let range = Range(firstMatch.range, in: content) else { return }

        // Check surrounding line context
        let lineRange = content.lineRange(for: range)
        let line = String(content[lineRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(
            line.contains("request.setValue(csrfToken.reveal(), forHTTPHeaderField: \"X-Codeium-Csrf-Token\")"),
            "Single .reveal() must be the X-Codeium-Csrf-Token header assignment, found: \(line)"
        )
    }

    /// Plan 2026-12-12-about-window.md (Codex plan review P3). The allowance for `AboutView.swift` exempts every
    /// `NSWorkspace` match in that file, so this test holds the file to one: the link buttons' shared browser open. The
    /// whole helper is matched, braces included, because a check of the line alone passed with the call wrapped in a
    /// loop or moved out of the helper (Codex stage review S2, 12 Dec 2026).
    func testAboutViewContainsExactlyOneWorkspaceOpen() throws {
        let file = repositoryRoot.appendingPathComponent("Sources/UsageBarRuntime/UI/AboutView.swift")
        let content = try String(contentsOf: file, encoding: .utf8)
        let regex = try NSRegularExpression(pattern: #"\bNSWorkspace\b"#)
        let matches = regex.matches(in: content, range: NSRange(content.startIndex..., in: content))
        XCTAssertEqual(matches.count, 1, "AboutView.swift must contain exactly one NSWorkspace use")
        let helper = """
                public static func openInBrowser(_ url: URL) {
                    NSWorkspace.shared.open(url)
                }

            """
        XCTAssertEqual(content.components(separatedBy: helper).count, 2, "the one NSWorkspace use must be openInBrowser's whole body")
        XCTAssertTrue(
            content.contains("open: @escaping @MainActor (URL) -> Void = AboutWindowController.openInBrowser"),
            "the controller's default open must be openInBrowser"
        )
    }

    func testAgyProcessLauncherContainsExactlyOneSecretRevealAtNonceExtraction() throws {
        let launcherFile = repositoryRoot.appendingPathComponent("Sources/UsageBarRuntime/Antigravity/AgyProcessLauncher.swift")
        let content = try String(contentsOf: launcherFile, encoding: .utf8)

        let pattern = #"\.reveal\s*\("#
        let regex = try NSRegularExpression(pattern: pattern)
        let matches = regex.matches(in: content, range: NSRange(content.startIndex..., in: content))

        XCTAssertEqual(matches.count, 1, "AgyProcessLauncher must contain exactly one .reveal() invocation")
        guard let firstMatch = matches.first,
              let range = Range(firstMatch.range, in: content) else { return }

        // Check surrounding line context
        let lineRange = content.lineRange(for: range)
        let line = String(content[lineRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(
            line.contains("let nonce = request.csrfToken?.reveal()"),
            "Single .reveal() must be the nonce extraction assignment, found: \(line)"
        )
    }

    func testAccessControlEnforcesNarrowProductionInitializers() throws {
        // 1. AntigravityUsageReader
        let readerFile = repositoryRoot.appendingPathComponent("Sources/UsageBarProviders/Antigravity/AntigravityUsageReader.swift")
        let readerContent = try String(contentsOf: readerFile, encoding: .utf8)
        let readerPublicInits = readerContent.components(separatedBy: "public init(")
        XCTAssertEqual(readerPublicInits.count, 2, "AntigravityUsageReader must have exactly one public init")
        let readerPublicSig = readerPublicInits[1].components(separatedBy: ")")[0]
        XCTAssertFalse(readerPublicSig.contains("executablePath:"), "Public init must not expose executablePath override")

        // 2. DarwinProcessEnumerator - Strict Public Whitelist
        let procEnumFile = repositoryRoot.appendingPathComponent("Sources/UsageBarRuntime/Antigravity/DarwinProcessEnumerator.swift")
        let procEnumContent = try String(contentsOf: procEnumFile, encoding: .utf8)

        let publicRegex = try NSRegularExpression(pattern: #"(?m)^\s*public\s+(?:(?:final|static)\s+)?(class|struct|enum|protocol|typealias|var|let|func|init)\b"#)
        let publicMatches = publicRegex.matches(in: procEnumContent, range: NSRange(procEnumContent.startIndex..., in: procEnumContent))

        // Allowed public declarations in DarwinProcessEnumerator.swift:
        // 1. public final class DarwinProcessEnumerator
        // 2. public init()
        // 3. public func processes(
        // 4. public func secretFlag(
        // 5. public func isAlive(
        // 6. public func currentProcessHandle()
        XCTAssertEqual(publicMatches.count, 6, "DarwinProcessEnumerator must contain exactly 6 public declarations")

        XCTAssertFalse(procEnumContent.contains("public typealias PIDsRunner"), "PIDsRunner must not be public")
        XCTAssertFalse(procEnumContent.contains("public typealias PIDPathRunner"), "PIDPathRunner must not be public")
        XCTAssertFalse(procEnumContent.contains("public typealias BSDInfoRunner"), "BSDInfoRunner must not be public")
        XCTAssertFalse(procEnumContent.contains("public typealias SysctlArgsRunner"), "SysctlArgsRunner must not be public")
        XCTAssertFalse(procEnumContent.contains("public typealias RawProcListPIDs"), "RawProcListPIDs must not be public")
        XCTAssertFalse(procEnumContent.contains("public typealias RawPIDPath"), "RawPIDPath must not be public")
        XCTAssertFalse(procEnumContent.contains("public typealias RawPIDInfo"), "RawPIDInfo must not be public")
        XCTAssertFalse(procEnumContent.contains("public static func runPIDPath"), "runPIDPath must not be public")
        XCTAssertFalse(procEnumContent.contains("public static func runBSDInfo"), "runBSDInfo must not be public")
        XCTAssertFalse(procEnumContent.contains("public static func runPIDs"), "runPIDs must not be public")
        XCTAssertFalse(procEnumContent.contains("public static func parseArgv"), "parseArgv must not be public")
        XCTAssertFalse(procEnumContent.contains("public static func extractCSRFToken"), "extractCSRFToken must not be public")

        // 3. DarwinListeningPortEnumerator - Strict Public Whitelist
        let portEnumFile = repositoryRoot.appendingPathComponent("Sources/UsageBarRuntime/Antigravity/DarwinListeningPortEnumerator.swift")
        let portEnumContent = try String(contentsOf: portEnumFile, encoding: .utf8)

        let portPublicMatches = publicRegex.matches(in: portEnumContent, range: NSRange(portEnumContent.startIndex..., in: portEnumContent))
        // Allowed public declarations in DarwinListeningPortEnumerator.swift:
        // 1. public final class DarwinListeningPortEnumerator
        // 2. public static let maxFDTableBytes
        // 3. public init(processEnumerator:)
        // 4. public func listeningTCPPorts(
        XCTAssertEqual(portPublicMatches.count, 4, "DarwinListeningPortEnumerator must contain exactly 4 public declarations")

        XCTAssertFalse(portEnumContent.contains("public typealias FDListRunner"), "FDListRunner must not be public")
        XCTAssertFalse(portEnumContent.contains("public typealias FDInfoRunner"), "FDInfoRunner must not be public")
        XCTAssertFalse(portEnumContent.contains("public typealias ScanObserver"), "ScanObserver must not be public")
        XCTAssertFalse(portEnumContent.contains("public typealias RawPIDInfoCall"), "RawPIDInfoCall must not be public")
        XCTAssertFalse(portEnumContent.contains("public typealias RawPIDFDInfoCall"), "RawPIDFDInfoCall must not be public")
        XCTAssertFalse(portEnumContent.contains("public struct LibprocResult"), "LibprocResult must not be public")
        XCTAssertFalse(portEnumContent.contains("public enum ScanOutcome"), "ScanOutcome must not be public")
        XCTAssertFalse(portEnumContent.contains("public static func captureFDList"), "captureFDList must not be public")
        XCTAssertFalse(portEnumContent.contains("public static func captureFDInfo"), "captureFDInfo must not be public")
        XCTAssertFalse(portEnumContent.contains("public static func normalisePorts"), "normalisePorts must not be public")

        // 4. CodexAuthFileCredentialSource - No public path parameter
        let codexCredFile = repositoryRoot.appendingPathComponent("Sources/UsageBarRuntime/Codex/CodexAuthFileCredentialSource.swift")
        let codexCredContent = try String(contentsOf: codexCredFile, encoding: .utf8)
        let codexCredPublicInits = codexCredContent.components(separatedBy: "public init(")
        XCTAssertEqual(codexCredPublicInits.count, 2, "CodexAuthFileCredentialSource must have exactly one public init")
        let codexCredPublicSig = codexCredPublicInits[1].components(separatedBy: ")")[0]
        XCTAssertFalse(codexCredPublicSig.contains("fileURL"), "Public init must not expose fileURL override")

        // 5. CodexUsageHTTPClient - No public endpoint parameter
        let codexHTTPFile = repositoryRoot.appendingPathComponent("Sources/UsageBarRuntime/Codex/CodexUsageHTTPClient.swift")
        let codexHTTPContent = try String(contentsOf: codexHTTPFile, encoding: .utf8)
        let codexHTTPPublicInits = codexHTTPContent.components(separatedBy: "public init(")
        XCTAssertEqual(codexHTTPPublicInits.count, 2, "CodexUsageHTTPClient must have exactly one public init")
        let codexHTTPPublicSig = codexHTTPPublicInits[1].components(separatedBy: ")")[0]
        XCTAssertFalse(codexHTTPPublicSig.contains("endpoint"), "Public init must not expose endpoint override")
    }

    /// Decision 1: exactly one subprocess construction is permitted across all production sources,
    /// located strictly in AgyProcessLauncher.swift.
    func testNoProductionFileInvokesSubprocess() throws {
        var sources: [String: String] = [:]
        for root in scanRoots {
            for url in try swiftFiles(under: root) {
                let relative = relativePath(of: url)
                sources[relative] = try String(contentsOf: url, encoding: .utf8)
            }
        }

        let subprocessPattern = #"(?:\brun(?:Subprocess|Command)\s*\(|\bProcess\s*\(|\bProcess\s*\.|\bNSTask\b|\bposix_spawn\b)"#
        let regex = try NSRegularExpression(pattern: subprocessPattern)

        var matchingFiles: [String] = []
        var totalMatches = 0
        for (relative, source) in sources {
            let matches = regex.matches(in: source, range: NSRange(source.startIndex..., in: source))
            if !matches.isEmpty {
                matchingFiles.append(relative)
                totalMatches += matches.count
            }
        }

        let permittedSubprocessFiles = [
            "Sources/UsageBarRuntime/Antigravity/AgyProcessLauncher.swift",
            "Sources/UsageBarRuntime/Claude/SecurityCLICredentialSource.swift",
        ]
        // Exactly two subprocess sites permitted: AgyProcessLauncher (Process()) and
        // SecurityCLICredentialSource (posix_spawn). Counting matches stops permitted files from quietly
        // growing additional spawns.
        XCTAssertEqual(totalMatches, 2, "Exactly two subprocess constructions permitted across all production sources")
        XCTAssertEqual(matchingFiles.sorted(), permittedSubprocessFiles.sorted(), "Subprocess construction is permitted only in AgyProcessLauncher.swift and SecurityCLICredentialSource.swift")

        // Synthetic second Process() in AgyProcessLauncher.swift fails
        let launcherPath = "Sources/UsageBarRuntime/Antigravity/AgyProcessLauncher.swift"
        let launcherSource = sources[launcherPath] ?? ""
        let doubleProcessSource = launcherSource + "\nlet p2 = Process()\n"
        let doubleMatches = regex.matches(in: doubleProcessSource, range: NSRange(doubleProcessSource.startIndex..., in: doubleProcessSource))
        XCTAssertEqual(doubleMatches.count, 2, "Synthetic second Process() in launcher must be detected")

        // Synthetic Process() in second file fails
        let otherFile = "Sources/UsageBarRuntime/Antigravity/AgyChildOwnershipStore.swift"
        let otherSource = (sources[otherFile] ?? "") + "\nlet p = Process()\n"
        let otherMatches = regex.matches(in: otherSource, range: NSRange(otherSource.startIndex..., in: otherSource))
        XCTAssertGreaterThan(otherMatches.count, 0, "Synthetic Process() in other file must be detected")
    }

    func testNegativeControlsEnforceForbiddenOperations() {
        // Process. is forbidden everywhere including launcher
        let processDotViolation = ForbiddenOperationTests.findViolations(
            sources: ["Sources/UsageBarRuntime/Antigravity/AgyProcessLauncher.swift": "Process.run(url, arguments: [])"],
            allowances: ForbiddenOperationTests.defaultAllowances,
            forbidden: ForbiddenOperationTests.defaultForbidden
        )
        XCTAssertTrue(processDotViolation.contains { $0.contains("Process") })

        // AgyProcessLauncher( is forbidden in UsageBarProviders
        let launcherViolation = ForbiddenOperationTests.findViolations(
            sources: ["Sources/UsageBarProviders/Antigravity/AntigravityUsageReader.swift": "let l = AgyProcessLauncher()"],
            allowances: ForbiddenOperationTests.defaultAllowances,
            forbidden: ForbiddenOperationTests.defaultForbidden
        )
        XCTAssertTrue(launcherViolation.contains { $0.contains("AgyProcessLauncher") })

        // AgyChildOwnershipStore( is forbidden in UsageBarProviders
        let storeViolation = ForbiddenOperationTests.findViolations(
            sources: ["Sources/UsageBarProviders/Antigravity/AntigravityUsageReader.swift": "let s = AgyChildOwnershipStore()"],
            allowances: ForbiddenOperationTests.defaultAllowances,
            forbidden: ForbiddenOperationTests.defaultForbidden
        )
        XCTAssertTrue(storeViolation.contains { $0.contains("AgyChildOwnershipStore") })

        // proc_pidfdinfo is forbidden in UsageBarProviders
        let providersViolation = ForbiddenOperationTests.findViolations(
            sources: ["Sources/UsageBarProviders/Antigravity/AntigravityUsageReader.swift": "let x = proc_pidfdinfo(1, 2, 3, nil, 0)"],
            allowances: ForbiddenOperationTests.defaultAllowances,
            forbidden: ForbiddenOperationTests.defaultForbidden
        )
        XCTAssertTrue(providersViolation.contains { $0.contains("proc_pidfdinfo") })

        // proc_pidfdinfo is forbidden in DarwinProcessEnumerator
        let procEnumViolation = ForbiddenOperationTests.findViolations(
            sources: ["Sources/UsageBarRuntime/Antigravity/DarwinProcessEnumerator.swift": "let x = proc_pidfdinfo(1, 2, 3, nil, 0)"],
            allowances: ForbiddenOperationTests.defaultAllowances,
            forbidden: ForbiddenOperationTests.defaultForbidden
        )
        XCTAssertTrue(procEnumViolation.contains { $0.contains("proc_pidfdinfo") })

        // proc_pidfdinfo is forbidden in AntigravityLoopbackHTTPClient
        let clientViolation = ForbiddenOperationTests.findViolations(
            sources: ["Sources/UsageBarRuntime/Antigravity/AntigravityLoopbackHTTPClient.swift": "let x = proc_pidfdinfo(1, 2, 3, nil, 0)"],
            allowances: ForbiddenOperationTests.defaultAllowances,
            forbidden: ForbiddenOperationTests.defaultForbidden
        )
        XCTAssertTrue(clientViolation.contains { $0.contains("proc_pidfdinfo") })

        // URLSession( is forbidden in DarwinListeningPortEnumerator
        let portEnumViolation = ForbiddenOperationTests.findViolations(
            sources: ["Sources/UsageBarRuntime/Antigravity/DarwinListeningPortEnumerator.swift": "let s = URLSession(configuration: .default)"],
            allowances: ForbiddenOperationTests.defaultAllowances,
            forbidden: ForbiddenOperationTests.defaultForbidden
        )
        XCTAssertTrue(portEnumViolation.contains { $0.contains("URLSession") })

        // NSWorkspace launch operations and bare shared aliasing are forbidden in CoordinatorStatusItem
        let coordinatorItemFile = "Sources/UsageBarRuntime/UI/CoordinatorStatusItem.swift"
        for launchSnippet in [
            "NSWorkspace.shared.open(url)",
            "NSWorkspace.shared.openApplication(at: url, configuration: conf, completionHandler: nil)",
            "NSWorkspace.shared.launchApplication(\"App\")",
            "let workspace = NSWorkspace.shared"
        ] {
            let launchViolation = ForbiddenOperationTests.findViolations(
                sources: [coordinatorItemFile: launchSnippet],
                allowances: ForbiddenOperationTests.defaultAllowances,
                forbidden: ForbiddenOperationTests.defaultForbidden
            )
            XCTAssertFalse(launchViolation.isEmpty, "Launch snippet '\(launchSnippet)' must be forbidden in \(coordinatorItemFile)")
        }

        // But wake-specific NSWorkspace expressions are permitted in CoordinatorStatusItem
        for wakeSnippet in [
            "let nc = NSWorkspace.shared.notificationCenter",
            "let name = NSWorkspace.didWakeNotification"
        ] {
            let wakeViolation = ForbiddenOperationTests.findViolations(
                sources: [coordinatorItemFile: wakeSnippet],
                allowances: ForbiddenOperationTests.defaultAllowances,
                forbidden: ForbiddenOperationTests.defaultForbidden
            )
            XCTAssertTrue(wakeViolation.isEmpty, "Wake expression '\(wakeSnippet)' must be permitted in \(coordinatorItemFile)")
        }
    }

    func testProtocolsDoNotHaveReciprocalDefaultsDroppingIntent() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let capFile = repoRoot.appendingPathComponent("Sources/UsageBarDomain/Capabilities.swift")
        let capContent = try String(contentsOf: capFile, encoding: .utf8)
        XCTAssertFalse(
            capContent.contains("func currentCredential(intent: Intent) throws -> ObservedAccessCredential {\n        try currentCredential()"),
            "ReadOnlyCredentialSource must not provide a reciprocal default dropping intent"
        )

        let readerFile = repoRoot.appendingPathComponent("Sources/UsageBarDomain/ReaderDescriptor.swift")
        let readerContent = try String(contentsOf: readerFile, encoding: .utf8)
        XCTAssertFalse(
            readerContent.contains("func read(intent: Intent) async throws -> ProviderReading {\n        try await read()"),
            "UsageReader must not provide a reciprocal default dropping intent"
        )
    }

    func testSharedTransportMechanicsContainsExactlyOneSessionConstructor() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let mechanicsFile = repoRoot.appendingPathComponent("Sources/UsageBarRuntime/HTTP/UsageHTTPTransportMechanics.swift")
        let content = try String(contentsOf: mechanicsFile, encoding: .utf8)
        let pattern = try NSRegularExpression(pattern: #"\bURLSession\s*\("#)
        let matches = pattern.matches(in: content, range: NSRange(location: 0, length: (content as NSString).length))
        XCTAssertEqual(
            matches.count, 1,
            "UsageHTTPTransportMechanics.swift must contain exactly 1 URLSession constructor call, found \(matches.count)"
        )
    }

    /// Mechanical guard: tests must never reference the production-only composition entry point.
    /// Live components (AgyBinaryResolver, AgyProcessLauncher, AgyChildOwnershipStore) are strictly
    /// reserved for production runtime, preventing test fallthrough to the host machine's live CLI.
    func testTestsDirectoryNeverReferencesProductionGraphLiveEntryPoint() throws {
        var testSources: [String: String] = [:]
        for url in try swiftFiles(under: "Tests") {
            let relative = relativePath(of: url)
            if relative.hasSuffix("ForbiddenOperationTests.swift") {
                continue
            }
            testSources[relative] = try String(contentsOf: url, encoding: .utf8)
        }

        let pattern = #"\bProductionGraph\s*\.\s*live\b"#
        let regex = try NSRegularExpression(pattern: pattern)

        var matchingFiles: [String] = []
        for (relative, source) in testSources {
            let matches = regex.matches(in: source, range: NSRange(source.startIndex..., in: source))
            if !matches.isEmpty {
                matchingFiles.append(relative)
            }
        }

        XCTAssertTrue(
            matchingFiles.isEmpty,
            "Tests must never reference ProductionGraph.live(): found in \(matchingFiles)"
        )

        // Synthetic control: verify that referencing ProductionGraph.live() triggers detection
        let syntheticSource = "let g = try! ProductionGraph.live()\n"
        let syntheticMatches = regex.matches(in: syntheticSource, range: NSRange(syntheticSource.startIndex..., in: syntheticSource))
        XCTAssertEqual(syntheticMatches.count, 1, "Synthetic reference to ProductionGraph.live() must be detected")
    }

    /// Mechanical guard: tests must never reference UserDefaults.standard.
    /// Isolated suite names must be used in tests to avoid mutating real user preferences.
    func testTestsDirectoryNeverReferencesUserDefaultsStandard() throws {
        var testSources: [String: String] = [:]
        for url in try swiftFiles(under: "Tests") {
            let relative = relativePath(of: url)
            if relative.hasSuffix("ForbiddenOperationTests.swift") {
                continue
            }
            testSources[relative] = try String(contentsOf: url, encoding: .utf8)
        }

        let pattern = #"\bUserDefaults\s*\.\s*standard\b"#
        let regex = try NSRegularExpression(pattern: pattern)

        var matchingFiles: [String] = []
        for (relative, source) in testSources {
            let matches = regex.matches(in: source, range: NSRange(source.startIndex..., in: source))
            if !matches.isEmpty {
                matchingFiles.append(relative)
            }
        }

        XCTAssertTrue(
            matchingFiles.isEmpty,
            "Tests must never reference UserDefaults.standard: found in \(matchingFiles)"
        )

        // Synthetic control: verify that referencing UserDefaults.standard triggers detection
        let syntheticSource = "let d = UserDefaults.standard\n"
        let syntheticMatches = regex.matches(in: syntheticSource, range: NSRange(syntheticSource.startIndex..., in: syntheticSource))
        XCTAssertEqual(syntheticMatches.count, 1, "Synthetic reference to UserDefaults.standard must be detected")
    }

    /// Mechanical guard: production sources must never construct a providerSpawnFailed with an empty string literal,
    /// must never declare a detail-free static providerSpawnFailed shim, and must never reference .providerSpawnFailed
    /// without arguments. Every spawn failure must provide a non-empty detail explaining why it failed.
    func testNoProductionSourceConstructsProviderSpawnFailedWithEmptyStringLiteral() throws {
        var productionSources: [String: String] = [:]
        for url in try swiftFiles(under: "Sources") {
            let relative = relativePath(of: url)
            let rawContent = try String(contentsOf: url, encoding: .utf8)
            productionSources[relative] = Self.strippingComments(from: rawContent)
        }

        let forbiddenPatterns = [
            #"static\s+(?:let|var)\s+providerSpawnFailed\b"#,
            #"\.providerSpawnFailed\b(?!\s*\()"#,
            ##"\.providerSpawnFailed\s*\(\s*(?:#*"\s*"#*|String\s*(?:\.\s*init)?\s*\(\s*\))\s*\)"##
        ]
        let regexes = try forbiddenPatterns.map { try NSRegularExpression(pattern: $0) }

        var matchingFiles: [String] = []
        for (relative, source) in productionSources {
            for regex in regexes {
                let matches = regex.matches(in: source, range: NSRange(source.startIndex..., in: source))
                if !matches.isEmpty {
                    matchingFiles.append("\(relative) (pattern: \(regex.pattern))")
                }
            }
        }

        XCTAssertTrue(
            matchingFiles.isEmpty,
            "Production sources must never declare or construct detail-free providerSpawnFailed: found in \(matchingFiles)"
        )

        // Synthetic controls: verify that all forbidden variants trigger detection
        let syntheticCases: [(String, String)] = [
            ("reinstated static shim", #"public static let providerSpawnFailed = Unavailability.providerSpawnFailed("Child process failed to start")"#),
            ("bare member access", #"let failure = ReadFailure.unavailable(.providerSpawnFailed)"#),
            ("empty standard string literal", #"let failure = ReadFailure.unavailable(.providerSpawnFailed(""))"#),
            ("empty whitespace string literal", #"let failure = ReadFailure.unavailable(.providerSpawnFailed("   "))"#),
            ("empty raw string literal", ##"let failure = ReadFailure.unavailable(.providerSpawnFailed(#""#))"##),
            ("empty raw whitespace string literal", ##"let failure = ReadFailure.unavailable(.providerSpawnFailed(#"   "#))"##),
            ("empty String() constructor", #"let failure = ReadFailure.unavailable(.providerSpawnFailed(String()))"#),
            ("empty String.init() constructor", #"let failure = ReadFailure.unavailable(.providerSpawnFailed(String.init()))"#)
        ]

        for (description, snippet) in syntheticCases {
            let cleanedSnippet = Self.strippingComments(from: snippet)
            let matched = regexes.contains { regex in
                !regex.matches(in: cleanedSnippet, range: NSRange(cleanedSnippet.startIndex..., in: cleanedSnippet)).isEmpty
            }
            XCTAssertTrue(matched, "Synthetic control must be detected: \(description)")
        }
    }

    static let loginItemForbidden = [#"\bSMAppService\b"#, #"\bServiceManagement\b"#, #"\.\s*mainApp\b"#]
    static let loginItemAllowances: [String: Set<String>] = [
        "Sources/UsageBarRuntime/LoginItem.swift": Set(loginItemForbidden),
        "Sources/quota-finch/main.swift": [#"\.\s*mainApp\b"#],
    ]

    func testLoginItemServiceStaysInItsFile() throws {
        var sources: [String: String] = [:]
        for root in ["Sources", "Tests"] {
            for url in try swiftFiles(under: root) {
                if url.lastPathComponent.hasPrefix("ForbiddenOperation") {
                    continue
                }
                let relative = relativePath(of: url)
                let content = try String(contentsOf: url, encoding: .utf8)
                sources[relative] = content
            }
        }

        let violations = Self.loginItemViolations(in: sources)
        XCTAssertTrue(
            violations.isEmpty,
            "Login item service or .mainApp referenced outside allowed files: \(violations)"
        )

        let syntheticNegative: [(String, String)] = [
            ("Tests/UsageBarDomainTests/X.swift", "try LoginItemControl.mainApp.register()"),
            ("Tests/UsageBarDomainTests/X.swift", "let control: LoginItemControl = .mainApp"),
            ("Sources/UsageBarRuntime/X.swift", "item.setLoginItem(.mainApp)"),
            ("Sources/quota-finch/main.swift", "_ = SMAppService.mainApp.status"),
            ("Tests/UsageBarDomainTests/X.swift", "import ServiceManagement"),
            ("Tests/UsageBarDomainTests/X.swift", #"let url = "https://example.invalid"; let control: LoginItemControl = .mainApp"#),
            ("Tests/UsageBarDomainTests/X.swift", #"let marker = "/*"; let control: LoginItemControl = .mainApp; let end = "*/""#),
            ("Tests/UsageBarDomainTests/X.swift", "foo() // SMAppService"),
            ("Tests/UsageBarDomainTests/X.swift", "// LoginItemControl.mainApp"),
            ("Tests/UsageBarDomainTests/X.swift", "let evidence = \"\"\"\n// \\(LoginItemControl.mainApp)\n\"\"\""),
        ]
        for (path, source) in syntheticNegative {
            let v = Self.loginItemViolations(in: [path: source])
            XCTAssertFalse(v.isEmpty, "Synthetic negative control must be detected: \(path): \(source)")
        }

        let syntheticPositive: [(String, String)] = [
            ("Tests/UsageBarDomainTests/X.swift", "LoginItemControl(status: { .enabled }, register: {}, unregister: {}, openSystemSettings: {})"),
            ("Sources/quota-finch/main.swift", "registerOnce(control: .mainApp, defaults: .standard, diagnostics: d)"),
        ]
        for (path, source) in syntheticPositive {
            let v = Self.loginItemViolations(in: [path: source])
            XCTAssertTrue(v.isEmpty, "Synthetic positive control must produce no violations: \(path): \(source)")
        }
    }

    /// Scans raw sources without comment stripping: comment stripping without a lexer hid code twice (reviews 1 and 2),
    /// so a comment that names a guarded token counts as a violation and must be reworded.
    static func loginItemViolations(in sources: [String: String]) -> [String] {
        findViolations(
            sources: sources,
            allowances: loginItemAllowances,
            forbidden: loginItemForbidden
        )
    }

    static func strippingComments(from source: String) -> String {
        var cleaned = source.replacingOccurrences(of: #"(?s)/\*.*?\*/"#, with: "", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: #"//.*"#, with: "", options: .regularExpression)
        return cleaned
    }
}
