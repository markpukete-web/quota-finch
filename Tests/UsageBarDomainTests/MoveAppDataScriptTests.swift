import XCTest

/// Runs `Tools/move-app-data.sh` against temporary folders and path-named settings domains, so nothing here
/// touches the real data folder or `~/Library/Preferences`.
final class MoveAppDataScriptTests: XCTestCase {
    private var root: URL!

    private var script: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // Repository Root
            .appendingPathComponent("Tools/move-app-data.sh")
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quota-finch-move-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        root = nil
        super.tearDown()
    }

    private struct Outcome {
        let status: Int32
        let output: String
    }

    private func launch(_ executable: String, _ arguments: [String]) throws -> Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Outcome(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }

    private func move(_ arguments: [String]) throws -> Outcome {
        try launch("/bin/bash", [script.path] + arguments)
    }

    private func domain(_ name: String) -> String {
        root.appendingPathComponent(name).path
    }

    private func write(_ domain: String, _ key: String, _ value: String) throws {
        let outcome = try launch("/usr/bin/defaults", ["write", domain, key, "-string", value])
        XCTAssertEqual(outcome.status, 0, outcome.output)
    }

    private func deleteKey(_ domain: String, _ key: String) throws {
        let outcome = try launch("/usr/bin/defaults", ["delete", domain, key])
        XCTAssertEqual(outcome.status, 0, outcome.output)
    }

    /// Reads through `defaults`, as the script does, so both see cfprefsd's view. Nil when the key is absent.
    private func read(_ domain: String, _ key: String) throws -> String? {
        let outcome = try launch("/usr/bin/defaults", ["read", domain, key])
        return outcome.status == 0 ? outcome.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    private func domainExists(_ domain: String) throws -> Bool {
        try launch("/usr/bin/defaults", ["read", domain]).status == 0
    }

    private func makeDataFolder(_ name: String, history: String) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        let historyFolder = folder.appendingPathComponent("history", isDirectory: true)
        try FileManager.default.createDirectory(at: historyFolder, withIntermediateDirectories: true)
        try Data(history.utf8).write(to: historyFolder.appendingPathComponent("samples-2026-09-30.jsonl"))
        return folder
    }

    private func history(in folder: URL) throws -> String {
        try String(contentsOf: folder.appendingPathComponent("history/samples-2026-09-30.jsonl"), encoding: .utf8)
    }

    // 1
    func testMovesTheFolderAndCopiesTheSettings() throws {
        let from = try makeDataFolder("old", history: "old\n")
        let to = root.appendingPathComponent("new", isDirectory: true)
        try write(domain("old-settings"), "settings.claudeSource", "claude.desktop.usage")
        try write(domain("old-settings"), "settings.appearance", "dark")

        let outcome = try move([from.path, to.path, domain("old-settings"), domain("new-settings")])

        XCTAssertEqual(outcome.status, 0, outcome.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: from.path), "the old folder must be gone after a move")
        XCTAssertEqual(try history(in: to), "old\n")
        XCTAssertEqual(try read(domain("new-settings"), "settings.claudeSource"), "claude.desktop.usage")
        XCTAssertEqual(try read(domain("new-settings"), "settings.appearance"), "dark")
        XCTAssertEqual(try read(domain("old-settings"), "settings.claudeSource"), "claude.desktop.usage",
                       "settings are copied, not moved, so the old name still holds them")
    }

    // 2
    func testRefusesWhenBothFoldersExistAndChangesNothing() throws {
        let from = try makeDataFolder("old", history: "old\n")
        let to = try makeDataFolder("new", history: "new\n")
        try write(domain("old-settings"), "settings.claudeSource", "claude.desktop.usage")

        let outcome = try move([from.path, to.path, domain("old-settings"), domain("new-settings")])

        XCTAssertEqual(outcome.status, 1, outcome.output)
        XCTAssertTrue(outcome.output.contains("changed nothing"), outcome.output)
        XCTAssertEqual(try history(in: from), "old\n")
        XCTAssertEqual(try history(in: to), "new\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: to.appendingPathComponent("old").path),
                       "the old folder must not be moved inside the new one")
        XCTAssertFalse(try domainExists(domain("new-settings")), "a refusal must not copy the settings either")
    }

    // 3: also the second-install case
    func testLeavesSettingsAloneOnceTheFolderHasMoved() throws {
        let from = root.appendingPathComponent("old", isDirectory: true)
        let to = try makeDataFolder("new", history: "new\n")
        try write(domain("old-settings"), "settings.appearance", "dark")
        try write(domain("new-settings"), "settings.appearance", "light")

        let outcome = try move([from.path, to.path, domain("old-settings"), domain("new-settings")])

        XCTAssertEqual(outcome.status, 0, outcome.output)
        XCTAssertTrue(outcome.output.contains("nothing to move"), outcome.output)
        XCTAssertEqual(try read(domain("new-settings"), "settings.appearance"), "light",
                       "a choice made in the new app after the move must survive a second install")
        XCTAssertEqual(try history(in: to), "new\n")
    }

    // 4
    func testDoesNothingWhenThereIsNothingToMove() throws {
        let from = root.appendingPathComponent("old", isDirectory: true)
        let to = root.appendingPathComponent("new", isDirectory: true)

        let outcome = try move([from.path, to.path, domain("old-settings"), domain("new-settings")])

        XCTAssertEqual(outcome.status, 0, outcome.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: to.path))
        XCTAssertFalse(try domainExists(domain("new-settings")))
    }

    // 5
    func testRejectsTheWrongNumberOfArguments() throws {
        let outcome = try move([root.path, root.path, domain("old-settings")])

        XCTAssertEqual(outcome.status, 2, outcome.output)
        XCTAssertTrue(outcome.output.contains("usage:"), outcome.output)
    }

    // 6: `defaults import` returns 0 when it cannot write (measured 30 Sep 2026)
    func testLeavesTheFolderWhereItIsWhenTheSettingsCannotBeCopied() throws {
        let from = try makeDataFolder("old", history: "old\n")
        let to = root.appendingPathComponent("new", isDirectory: true)
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        try write(domain("old-settings"), "settings.claudeSource", "claude.desktop.usage")

        let outcome = try move([from.path, to.path, domain("old-settings"), locked.appendingPathComponent("settings").path])

        XCTAssertEqual(outcome.status, 1, outcome.output)
        XCTAssertTrue(outcome.output.contains("could not copy"), outcome.output)
        XCTAssertEqual(try history(in: from), "old\n", "the folder must stay put when the settings did not copy")
        XCTAssertFalse(FileManager.default.fileExists(atPath: to.path))
    }

    // 7: `defaults` reads an unreadable file and a missing one the same way (measured 30 Sep 2026)
    func testRefusesSettingsItCannotRead() throws {
        let from = try makeDataFolder("old", history: "old\n")
        let to = root.appendingPathComponent("new", isDirectory: true)
        try Data("not a plist\n".utf8).write(to: root.appendingPathComponent("old-settings.plist"))

        let outcome = try move([from.path, to.path, domain("old-settings"), domain("new-settings")])

        XCTAssertEqual(outcome.status, 1, outcome.output)
        XCTAssertTrue(outcome.output.contains("cannot read"), outcome.output)
        XCTAssertEqual(try history(in: from), "old\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: to.path))
        XCTAssertFalse(try domainExists(domain("new-settings")))
    }

    // 8: Sol's F4 — a copy left by a failed move must not survive into the retry
    func testRetryAfterAFailedMoveCopiesTheSettingsAfresh() throws {
        let data = root.appendingPathComponent("data", isDirectory: true)
        let from = data.appendingPathComponent("old", isDirectory: true)
        let to = data.appendingPathComponent("new", isDirectory: true)
        try FileManager.default.createDirectory(at: from.appendingPathComponent("history"), withIntermediateDirectories: true)
        try Data("old\n".utf8).write(to: from.appendingPathComponent("history/samples-2026-09-30.jsonl"))
        try write(domain("old-settings"), "settings.claudeSource", "claude.desktop.usage")
        try write(domain("old-settings"), "settings.appearance", "dark")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: data.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: data.path) }

        let first = try move([from.path, to.path, domain("old-settings"), domain("new-settings")])

        XCTAssertEqual(first.status, 1, first.output)
        XCTAssertTrue(first.output.contains("could not move"), first.output)
        XCTAssertEqual(try history(in: from), "old\n")

        try write(domain("old-settings"), "settings.appearance", "light")
        try deleteKey(domain("old-settings"), "settings.claudeSource")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: data.path)

        let retry = try move([from.path, to.path, domain("old-settings"), domain("new-settings")])

        XCTAssertEqual(retry.status, 0, retry.output)
        XCTAssertEqual(try history(in: to), "old\n")
        XCTAssertEqual(try read(domain("new-settings"), "settings.appearance"), "light")
        XCTAssertNil(try read(domain("new-settings"), "settings.claudeSource"),
                     "the retry replaces the earlier copy rather than merging into it")
    }

    // 9: `mv` would move a link, not what it points at
    func testRefusesALinkOrAFile() throws {
        let real = try makeDataFolder("real", history: "real\n")
        let link = root.appendingPathComponent("old-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let linked = try move([link.path, root.appendingPathComponent("new").path,
                               domain("old-settings"), domain("new-settings")])

        XCTAssertEqual(linked.status, 1, linked.output)
        XCTAssertTrue(linked.output.contains("is a link or not a folder"), linked.output)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), real.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("new").path))

        let file = root.appendingPathComponent("new-file")
        try Data("x".utf8).write(to: file)

        let onFile = try move([real.path, file.path, domain("old-settings"), domain("new-settings")])

        XCTAssertEqual(onFile.status, 1, onFile.output)
        XCTAssertTrue(onFile.output.contains("is a link or not a folder"), onFile.output)
        XCTAssertEqual(try history(in: real), "real\n")
    }

    // 10: Sol's F9 — in a locked folder `defaults delete` exits 1 and the keys stay (measured 30 Sep 2026)
    func testRefusesWhenItCannotClearTheTarget() throws {
        let from = try makeDataFolder("old", history: "old\n")
        let to = root.appendingPathComponent("new", isDirectory: true)
        try write(domain("old-settings"), "settings.appearance", "dark")
        try deleteKey(domain("old-settings"), "settings.appearance") // readable, and now empty
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let lockedDomain = locked.appendingPathComponent("settings").path
        try write(lockedDomain, "settings.claudeSource", "claude.desktop.usage")
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: lockedDomain + ".plist")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }

        let outcome = try move([from.path, to.path, domain("old-settings"), lockedDomain])

        XCTAssertEqual(outcome.status, 1, outcome.output)
        XCTAssertTrue(outcome.output.contains("could not clear"), outcome.output)
        XCTAssertEqual(try history(in: from), "old\n", "stale settings must not travel with the data")
        XCTAssertFalse(FileManager.default.fileExists(atPath: to.path))
    }

    // 11: an unreadable target could hide stale settings from the clear check (Sol, round 3)
    func testRefusesATargetItCannotRead() throws {
        let from = try makeDataFolder("old", history: "old\n")
        let to = root.appendingPathComponent("new", isDirectory: true)
        try write(domain("old-settings"), "settings.appearance", "dark")
        try deleteKey(domain("old-settings"), "settings.appearance") // readable, and now empty
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let lockedDomain = locked.appendingPathComponent("settings").path
        try write(lockedDomain, "settings.claudeSource", "claude.desktop.usage")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDomain + ".plist")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lockedDomain + ".plist")
        }

        let outcome = try move([from.path, to.path, domain("old-settings"), lockedDomain])

        XCTAssertEqual(outcome.status, 1, outcome.output)
        XCTAssertTrue(outcome.output.contains("cannot read"), outcome.output)
        XCTAssertEqual(try history(in: from), "old\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: to.path))
    }

    // 12: a failed export must stop the move, with a message that names the domain (Sol, round 3)
    func testStopsWhenItCannotReadTheTargetBack() throws {
        let from = try makeDataFolder("old", history: "old\n")
        let to = root.appendingPathComponent("new", isDirectory: true)
        try write(domain("old-settings"), "settings.appearance", "dark")
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let wrapper = bin.appendingPathComponent("defaults")
        try Data("""
            #!/bin/bash
            if [ "$1" = export ] && [ "$2" = "\(domain("new-settings"))" ]; then exit 23; fi
            exec /usr/bin/defaults "$@"
            """.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)

        let outcome = try launch("/usr/bin/env", ["PATH=\(bin.path):/usr/bin:/bin", "/bin/bash", script.path,
                                                   from.path, to.path, domain("old-settings"), domain("new-settings")])

        XCTAssertEqual(outcome.status, 1, outcome.output)
        XCTAssertTrue(outcome.output.contains("could not read the settings in"), outcome.output)
        XCTAssertEqual(try history(in: from), "old\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: to.path))
    }
}
