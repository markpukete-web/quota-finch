import XCTest
@testable import UsageBarDomain

final class ForbiddenOperationMatcherTests: XCTestCase {
    func testMatchesDirectProcessLaunch() {
        let sources = [
            "Sources/UsageBarProviders/BadReader.swift": "let task = Process()\ntask.launch()"
        ]
        let violations = ForbiddenOperationTests.findViolations(
            sources: sources,
            allowances: [:],
            forbidden: ForbiddenOperationTests.defaultForbidden
        )
        XCTAssertEqual(violations.count, 1)
        XCTAssertTrue(violations[0].contains(#"\bProcess\s*\("#))
    }

    func testMatchesProcessWithWhitespace() {
        let sources = [
            "Sources/UsageBarProviders/BadReader.swift": "let task = Process ()"
        ]
        let violations = ForbiddenOperationTests.findViolations(
            sources: sources,
            allowances: [:],
            forbidden: ForbiddenOperationTests.defaultForbidden
        )
        XCTAssertEqual(violations.count, 1)
    }

    func testDoesNotMatchProcessHandle() {
        let sources = [
            "Sources/UsageBarDomain/Capabilities.swift": "let handle = ProcessHandle(pid: 1, startTime: Date(), startTimeMicros: 1_000_000_000, executablePath: \"foo\")"
        ]
        let violations = ForbiddenOperationTests.findViolations(
            sources: sources,
            allowances: [:],
            forbidden: ForbiddenOperationTests.defaultForbidden
        )
        XCTAssertTrue(violations.isEmpty)
    }

    func testAllowsExplicitlyPermittedTokensInAllowListedFile() {
        let pattern = #"\bSecureFileStore\."#
        let allowListedPath = "Sources/UsageBarRuntime/FileProviderStateStore.swift"
        let sources = [
            allowListedPath: "let store = SecureFileStore.prepareDirectory(url)"
        ]
        let allowances = [
            allowListedPath: Set([pattern])
        ]
        let violations = ForbiddenOperationTests.findViolations(
            sources: sources,
            allowances: allowances,
            forbidden: [pattern]
        )
        XCTAssertTrue(violations.isEmpty)
    }

    func testRejectsPermittedTokenWhenInNonAllowListedFile() {
        let pattern = #"\bSecureFileStore\."#
        let nonAllowListedPath = "Sources/UsageBarProviders/ClaudeReader.swift"
        let sources = [
            nonAllowListedPath: "let store = SecureFileStore.prepareDirectory(url)"
        ]
        let allowances = [
            "Sources/UsageBarRuntime/FileProviderStateStore.swift": Set([pattern])
        ]
        let violations = ForbiddenOperationTests.findViolations(
            sources: sources,
            allowances: allowances,
            forbidden: [pattern]
        )
        XCTAssertEqual(violations.count, 1)
        XCTAssertTrue(violations[0].contains(nonAllowListedPath))
    }

    func testExactAllowanceCoverageAndIsolationForEveryAllowanceEntry() {
        let snippetForPattern: [String: String] = [
            #"\bProcess\s*\("#: "let p = Process()",
            #"\bNSTask\b"#: "let t: NSTask? = nil",
            #"\bposix_spawn"#: "posix_spawn(&pid, path, nil, nil, argv, envp)",
            #"\bNSWorkspace\b(?!\s*\.\s*(?:shared\s*\.\s*notificationCenter|didWakeNotification|willSleepNotification)\b)"#: "NSWorkspace.shared.open(url)",
            #"\bURLSession\s*\("#: "let s = URLSession(configuration: .default)",
            #"URLSession\.shared"#: "let s = URLSession.shared.dataTask(with: req)",
            #"\bSecItemUpdate\b"#: "SecItemUpdate(query, attrs)",
            #"\bSecItemAdd\b"#: "SecItemAdd(query, &result)",
            #"\bSecItemDelete\b"#: "SecItemDelete(query)",
            #"\bSecItemCopyMatching\b"#: "SecItemCopyMatching(query, &result)",
            #"/v1/oauth/token"#: "let url = \"https://api.anthropic.com/v1/oauth/token\"",
            #"/v1/messages"#: "let url = \"https://api.anthropic.com/v1/messages\"",
            #"\bFileProviderStateStore\s*\("#: "let store = FileProviderStateStore(directory: dir)",
            #"\bFileSnapshotCache\s*\("#: "let cache = FileSnapshotCache(directory: dir)",
            #"\bSecureFileStore\."#: "SecureFileStore.prepareDirectory(dir)",
            #"\brefreshToken\b"#: "let token = refreshToken",
            #"\bproc_listallpids\b"#: "let count = proc_listallpids(nil, 0)",
            #"\bproc_pidpath\b"#: "let len = proc_pidpath(pid, &buf, 1024)",
            #"\bproc_pidinfo\b"#: "let ret = proc_pidinfo(pid, 1, 0, &info, 64)",
            #"\bproc_pidfdinfo\b"#: "let ret = proc_pidfdinfo(pid, fd, 3, &info, 792)",
            #"\bsysctl\s*\("#: "let res = sysctl(&mib, 4, &buf, &size, nil, 0)",
            #"\bDarwinProcessEnumerator\s*\("#: "let p = DarwinProcessEnumerator()",
            #"\bDarwinListeningPortEnumerator\s*\("#: "let p = DarwinListeningPortEnumerator(processEnumerator: proc)",
            #"\bURLCredential\s*\(\s*trust:"#: "let cred = URLCredential(trust: serverTrust)",
            #"\bAntigravityLoopbackHTTPClient\s*\("#: "let client = AntigravityLoopbackHTTPClient()",
            #"\.reveal\s*\("#: "let str = secret.reveal()",
            #"\bProcess\s*\."#: "Process.run(url, arguments: [])",
            #"\bAgyProcessLauncher\s*\("#: "let l = AgyProcessLauncher()",
            #"\bAgyChildOwnershipStore\s*\("#: "let s = AgyChildOwnershipStore()"
        ]

        for (allowedFile, allowedPatterns) in ForbiddenOperationTests.defaultAllowances {
            // 1. Allowed patterns pass in this file
            for pattern in allowedPatterns {
                let snippet = snippetForPattern[pattern]!
                let violations = ForbiddenOperationTests.findViolations(
                    sources: [allowedFile: snippet],
                    allowances: ForbiddenOperationTests.defaultAllowances,
                    forbidden: ForbiddenOperationTests.defaultForbidden
                )
                XCTAssertEqual(violations, [], "Allowed pattern \(pattern) must pass in \(allowedFile)")

                // 2. Allowed pattern fails in non-allowed file
                let otherFile = "Sources/UsageBarProviders/OtherFile.swift"
                let otherViolations = ForbiddenOperationTests.findViolations(
                    sources: [otherFile: snippet],
                    allowances: ForbiddenOperationTests.defaultAllowances,
                    forbidden: ForbiddenOperationTests.defaultForbidden
                )
                XCTAssertEqual(otherViolations.count, 1, "Allowed pattern \(pattern) must fail in \(otherFile)")
            }

            // 3. Every OTHER forbidden pattern still fails when placed in this allowed file
            let otherPatterns = Set(ForbiddenOperationTests.defaultForbidden).subtracting(allowedPatterns)
            for pattern in otherPatterns {
                let snippet = snippetForPattern[pattern]!
                let violations = ForbiddenOperationTests.findViolations(
                    sources: [allowedFile: snippet],
                    allowances: ForbiddenOperationTests.defaultAllowances,
                    forbidden: ForbiddenOperationTests.defaultForbidden
                )
                XCTAssertEqual(violations.count, 1, "Unallowed pattern \(pattern) must fail in \(allowedFile)")
            }
        }
    }

    func testMatchesEveryForbiddenTokenIndividually() {
        let tokenSnippets: [(pattern: String, snippet: String)] = [
            (#"\bProcess\s*\("#, "let p = Process()"),
            (#"\bNSTask\b"#, "let t: NSTask? = nil"),
            (#"\bposix_spawn"#, "posix_spawn(&pid, path, nil, nil, argv, envp)"),
            (#"\bNSWorkspace\b(?!\s*\.\s*(?:shared\s*\.\s*notificationCenter|didWakeNotification|willSleepNotification)\b)"#, "NSWorkspace.shared.open(url)"),
            (#"\bURLSession\s*\("#, "let s = URLSession(configuration: .default)"),
            (#"URLSession\.shared"#, "let s = URLSession.shared.dataTask(with: req)"),
            (#"\bSecItemUpdate\b"#, "SecItemUpdate(query, attrs)"),
            (#"\bSecItemAdd\b"#, "SecItemAdd(query, &result)"),
            (#"\bSecItemDelete\b"#, "SecItemDelete(query)"),
            (#"\bSecItemCopyMatching\b"#, "SecItemCopyMatching(query, &result)"),
            (#"/v1/oauth/token"#, "let url = \"https://api.anthropic.com/v1/oauth/token\""),
            (#"/v1/messages"#, "let url = \"https://api.anthropic.com/v1/messages\""),
            (#"\bFileProviderStateStore\s*\("#, "let store = FileProviderStateStore(directory: dir)"),
            (#"\bFileSnapshotCache\s*\("#, "let cache = FileSnapshotCache(directory: dir)"),
            (#"\bSecureFileStore\."#, "SecureFileStore.prepareDirectory(dir)"),
            (#"\brefreshToken\b"#, "let token = refreshToken"),
            (#"\bproc_listallpids\b"#, "let count = proc_listallpids(nil, 0)"),
            (#"\bproc_pidpath\b"#, "let len = proc_pidpath(pid, &buf, 1024)"),
            (#"\bproc_pidinfo\b"#, "let ret = proc_pidinfo(pid, 1, 0, &info, 64)"),
            (#"\bproc_pidfdinfo\b"#, "let ret = proc_pidfdinfo(pid, fd, 3, &info, 792)"),
            (#"\bsysctl\s*\("#, "let res = sysctl(&mib, 4, &buf, &size, nil, 0)"),
            (#"\bDarwinProcessEnumerator\s*\("#, "let p = DarwinProcessEnumerator()"),
            (#"\bDarwinListeningPortEnumerator\s*\("#, "let p = DarwinListeningPortEnumerator(processEnumerator: proc)"),
            (#"\bURLCredential\s*\(\s*trust:"#, "let cred = URLCredential(trust: serverTrust)"),
            (#"\bAntigravityLoopbackHTTPClient\s*\("#, "let client = AntigravityLoopbackHTTPClient()"),
            (#"\.reveal\s*\("#, "let s = secret.reveal()"),
            (#"\bProcess\s*\."#, "Process.run(url, arguments: [])"),
            (#"\bAgyProcessLauncher\s*\("#, "let l = AgyProcessLauncher()"),
            (#"\bAgyChildOwnershipStore\s*\("#, "let s = AgyChildOwnershipStore()")
        ]

        // Assert all default forbidden patterns are tested
        let coveredPatterns = Set(tokenSnippets.map(\.pattern))
        let expectedPatterns = Set(ForbiddenOperationTests.defaultForbidden)
        XCTAssertEqual(coveredPatterns, expectedPatterns, "Every forbidden pattern must have a negative control fixture")

        for item in tokenSnippets {
            let path = "Sources/UsageBarDomain/TestFile.swift"
            let sources = [path: item.snippet]
            let violations = ForbiddenOperationTests.findViolations(
                sources: sources,
                allowances: [:],
                forbidden: [item.pattern]
            )
            XCTAssertEqual(
                violations.count, 1,
                "Expected pattern \(item.pattern) to match snippet: \(item.snippet)"
            )
        }
    }
}
