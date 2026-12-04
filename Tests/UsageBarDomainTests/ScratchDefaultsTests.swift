import XCTest

final class ScratchDefaultsTests: XCTestCase {
    /// The store must land in its own folder, not in ~/Library/Preferences, and leave nothing behind.
    /// Polls because cfprefsd writes the plist asynchronously; it appeared within 3 s when measured.
    func testStoreLivesInItsOwnFolderAndRemoveDeletesIt() throws {
        let scratch = try ScratchDefaults()
        let plist = scratch.directory.appendingPathComponent("settings.plist")

        scratch.defaults.set("dark", forKey: "settings.appearance")
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: plist.path), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: plist.path),
                      "the suite's plist must be written inside the scratch folder")

        scratch.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.directory.path),
                       "remove() must delete the scratch folder")
    }
}
