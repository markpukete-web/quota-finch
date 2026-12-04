import Foundation
import XCTest

/// A settings store for one test, kept out of `~/Library/Preferences`.
///
/// Tests used to name a suite `dev.markma.claude-usage-bar.tests.<UUID>`. `removePersistentDomain(forName:)`
/// empties such a domain but leaves a 42-byte plist behind, and 1,203 had built up by 30 Sep 2026. Deleting the
/// file straight afterwards does not help: cfprefsd wrote it back 4 to 24 s later for 50 of 50 suites (measured
/// 30 Sep 2026). A suite named by an absolute path keeps its plist at that path instead, so the store lives in a
/// temporary folder that `remove()` deletes. `UserDefaults` does not document path suites; if a macOS release
/// stops honouring them, `ScratchDefaultsTests` fails because the plist no longer appears in the folder.
struct ScratchDefaults {
    let suiteName: String
    let defaults: UserDefaults
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("quota-finch-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = directory.appendingPathComponent("settings").path
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    func remove() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }
}
