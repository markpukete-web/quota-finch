import XCTest

/// Sources install.sh without running it (the file runs `main` only when executed) and checks the decisions that
/// keep Mark's data safe: whether a job is really unloaded, what to advise when the install stops, and whether the
/// new app stayed running. HOME is a temporary folder, and each test defines launchctl, pgrep and sleep as shell
/// functions where it needs them.
///
/// Every other launchctl, pkill, pgrep, swift, codesign, xcrun and security on PATH is a stand-in that fails. If
/// install.sh ever ran `main` on sourcing, or a version without the guard were sourced, build.sh and launchctl would
/// fail here instead of signing with Mark's key and stopping his app (Luna, plan review round 3). The readiness test
/// alone uses the real pgrep and ps, to look at real stand-in processes.
final class InstallRecoveryTests: XCTestCase {
    private var home: URL!

    private var installScript: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // Repository Root
            .appendingPathComponent("install.sh")
    }

    private var blocked: URL { home.appendingPathComponent("blocked", isDirectory: true) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("quota-finch-install-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Library/LaunchAgents"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        for name in ["launchctl", "pkill", "pgrep", "swift", "codesign", "xcrun", "security"] {
            let stub = blocked.appendingPathComponent(name)
            try Data("#!/bin/sh\necho \"BLOCKED \(name)\" >&2\nexit 97\n".utf8).write(to: stub)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        }
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: home)
        home = nil
        super.tearDown()
    }

    private struct Outcome {
        let status: Int32
        let output: String
    }

    /// Runs `body` in bash after sourcing install.sh, with HOME set to the temporary folder and the stand-ins first
    /// on PATH.
    private func sourced(_ body: String) throws -> Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "source \"$1\"\n" + body, "bash", installScript.path]
        process.environment = ["HOME": home.path, "PATH": "\(blocked.path):/usr/bin:/bin:/usr/sbin:/sbin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Outcome(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }

    private func make(_ relativePath: String, folder: Bool) throws {
        let url = home.appendingPathComponent(relativePath)
        if folder {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } else {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
    }

    func testSourcingRunsNothing() throws {
        let outcome = try sourced(":")

        XCTAssertEqual(outcome.status, 0, outcome.output)
        XCTAssertFalse(outcome.output.contains("BLOCKED"), outcome.output)
    }

    // Recovery. 113 is launchctl's "Could not find service" (measured 30 Sep 2026); 73 stands in for any other error.
    // pgrep exits 1 when it finds nothing and 0 when it finds a match. Each job answers for itself (Sol, F12).
    private func recovery(newJob: Int32, oldJob: Int32, pgrepStatus: Int32) throws -> Outcome {
        try sourced("""
            launchctl() {
              if [ "$1" = print ]; then
                case "$2" in
                  */dev.markma.quota-finch) return \(newJob) ;;
                  *) return \(oldJob) ;;
                esac
              fi
              return 0
            }
            pgrep() { return \(pgrepStatus); }
            sleep() { :; }
            recovery_steps
            """)
    }

    private func dataMovedByAnEarlierAttempt() throws {
        try make("Library/LaunchAgents/dev.markma.claude-usage-bar.plist", folder: false)
        try make("Library/Application Support/dev.markma.quota-finch/history", folder: true)
    }

    /// Sol's round-2 sequence: an earlier attempt moved the data and failed. The old app must not be started until
    /// the data is back.
    func testAfterAnEarlierMoveTheAdviceIsToMoveTheDataBackFirst() throws {
        try dataMovedByAnEarlierAttempt()

        let outcome = try recovery(newJob: 113, oldJob: 113, pgrepStatus: 1)

        XCTAssertTrue(outcome.output.contains("move it back, and only if that succeeds"), outcome.output)
        XCTAssertTrue(outcome.output.contains("Tools/move-app-data.sh"), outcome.output)
        XCTAssertFalse(outcome.output.contains("has not moved"), outcome.output)
    }

    /// Sol, F10 and F12: while either job is loaded or unknown, or a copy of either app runs, something could write
    /// to the folder mid-move, so no command that moves the data may be printed.
    func testNoMoveIsAdvisedWhileEitherAppCouldStillWrite() throws {
        try dataMovedByAnEarlierAttempt()

        assertNoMoveAdvised(try recovery(newJob: 0, oldJob: 113, pgrepStatus: 1),
                            because: "dev.markma.quota-finch is still loaded after bootout")
        assertNoMoveAdvised(try recovery(newJob: 113, oldJob: 0, pgrepStatus: 1),
                            because: "dev.markma.claude-usage-bar is still loaded after bootout")
        assertNoMoveAdvised(try recovery(newJob: 113, oldJob: 73, pgrepStatus: 1),
                            because: "dev.markma.claude-usage-bar is in an unknown state")
        assertNoMoveAdvised(try recovery(newJob: 113, oldJob: 113, pgrepStatus: 0),
                            because: "a copy of the app is still running")
    }

    private func assertNoMoveAdvised(_ outcome: Outcome, because reason: String,
                                     file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(outcome.output.contains(reason), outcome.output, file: file, line: line)
        XCTAssertTrue(outcome.output.contains("do not move the data"), outcome.output, file: file, line: line)
        // Sol, round 5: the condition must name both jobs and both apps, or following it could still let one write.
        let until = "until 'launchctl print gui/\(getuid())/dev.markma.quota-finch' and "
            + "'launchctl print gui/\(getuid())/dev.markma.claude-usage-bar' both cannot find the service, "
            + "and no quota-finch or claude-usage-bar process is left"
        XCTAssertTrue(outcome.output.contains(until), outcome.output, file: file, line: line)
        XCTAssertFalse(outcome.output.contains("Tools/move-app-data.sh"), outcome.output, file: file, line: line)
    }

    func testBeforeTheMoveTheAdviceIsToStartTheOldApp() throws {
        try make("Library/LaunchAgents/dev.markma.claude-usage-bar.plist", folder: false)
        try make("Library/Application Support/dev.markma.claude-usage-bar/history", folder: true)

        let outcome = try sourced("recovery_steps")

        XCTAssertTrue(outcome.output.contains("has not moved"), outcome.output)
        XCTAssertTrue(outcome.output.contains("launchctl bootstrap"), outcome.output)
        XCTAssertFalse(outcome.output.contains("move it back"), outcome.output)
    }

    // Unload. 73 stands in for any launchctl error other than "not found". The first `foundFor` prints find the job,
    // as they did in the probe while the job's program was stopping, and the rest return `printStatus`.
    private func unload(printStatus: Int32, foundFor: Int = 0) throws -> Outcome {
        try sourced("""
            prints=0
            launchctl() {
              if [ "$1" = print ]; then
                prints=$((prints + 1))
                if [ "$prints" -le \(foundFor) ]; then return 0; fi
                return \(printStatus)
              fi
              return 0
            }
            sleep() { :; }
            ensure_unloaded dev.markma.claude-usage-bar
            echo WENT-ON
            """)
    }

    func testUnloadGoesOnWhenLaunchdSaysTheJobIsGone() throws {
        let outcome = try unload(printStatus: 113)

        XCTAssertEqual(outcome.status, 0, outcome.output)
        XCTAssertTrue(outcome.output.contains("WENT-ON"), outcome.output)
    }

    /// The 18:29 reinstall on 30 Sep 2026 stopped because it looked once, straight after bootout. A job whose program
    /// ignores SIGTERM was found for 5.3 s after bootout (probe-ignore.log), so six prints a second apart must pass.
    func testUnloadWaitsForAJobThatIsStillStopping() throws {
        let outcome = try unload(printStatus: 113, foundFor: 6)

        XCTAssertEqual(outcome.status, 0, outcome.output)
        XCTAssertTrue(outcome.output.contains("WENT-ON"), outcome.output)
    }

    func testUnloadStopsWhenTheJobIsStillLoaded() throws {
        let outcome = try unload(printStatus: 0)

        XCTAssertEqual(outcome.status, 1, outcome.output)
        XCTAssertTrue(outcome.output.contains("still loaded after bootout"), outcome.output)
        XCTAssertFalse(outcome.output.contains("WENT-ON"), outcome.output)
    }

    func testUnloadStopsWhenLaunchctlCannotTell() throws {
        let outcome = try unload(printStatus: 73)

        XCTAssertEqual(outcome.status, 1, outcome.output)
        XCTAssertTrue(outcome.output.contains("unknown state (launchctl print exit 73)"), outcome.output)
        XCTAssertFalse(outcome.output.contains("WENT-ON"), outcome.output)
    }

    // Readiness, against real processes and the real pgrep and ps. `exec -a` starts /bin/cat with its whole command
    // line set to a chosen path, as launchd starts the app, and cat waits on the open pipe. A copy of an executable
    // cannot stand in: this macOS kills copies of system binaries at launch (measured 30 Sep 2026).
    private func standIn(commandLine: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "exec -a \"$1\" /bin/cat", "bash", commandLine]
        process.standardInput = Pipe()
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        Thread.sleep(forTimeInterval: 0.3) // until exec has replaced bash
        return process
    }

    /// The whole output, trimmed: "RUNNING" or "NOT-RUNNING". Compared exactly, because one contains the other.
    /// Only sleep is a function; `onWait` runs where the 5 s wait would.
    private func readiness(onWait: String = ":") throws -> String {
        try sourced("""
            pgrep() { /usr/bin/pgrep "$@"; }
            sleep() { if [ "$1" = 5 ]; then \(onWait); fi; }
            if new_app_running; then echo RUNNING; else echo NOT-RUNNING; fi
            """).output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testTheNewAppCountsAsRunningOnlyIfTheInstalledExecutableRunsAndStays() throws {
        let applications = home.appendingPathComponent("Applications")
        XCTAssertEqual(try readiness(), "NOT-RUNNING", "nothing is running")

        let lookalike = try standIn(commandLine: applications.appendingPathComponent("Quota FinchXapp/Contents/MacOS/quota-finch").path)
        defer { lookalike.terminate(); lookalike.waitUntilExit() }
        XCTAssertEqual(try readiness(), "NOT-RUNNING", "a look-alike path must not count (Sol, F11)")

        let installed = try standIn(commandLine: applications.appendingPathComponent("Quota Finch.app/Contents/MacOS/quota-finch").path)
        defer { installed.terminate(); installed.waitUntilExit() }
        XCTAssertEqual(try readiness(), "RUNNING", "the installed executable is running")

        XCTAssertEqual(try readiness(onWait: "kill -9 \(installed.processIdentifier); /bin/sleep 0.3"), "NOT-RUNNING",
                       "an app that dies during the 5 s wait must not count")
    }
}
