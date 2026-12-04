import XCTest
@testable import UsageBarRuntime

/// The bundle id, the LaunchAgent label and the data folder are one name, and the executable is one more, across
/// ProductionGraph, build.sh, install.sh and uninstall.sh. If they drift, install.sh moves history to a folder the
/// app never reads, and the build still passes.
final class AppIdentityTests: XCTestCase {
    private let identity = "dev.markma.quota-finch"
    private let executable = "quota-finch"

    private func repositoryFile(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // Repository Root
            .appendingPathComponent(name)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func captures(_ pattern: String, in text: String) throws -> [String] {
        let regex = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    func testDataFolderBundleIdsAndLabelsAreOneName() throws {
        XCTAssertEqual(ProductionGraph.defaultDataDirectory().lastPathComponent, identity,
                       "the folder the app opens when no storage directory is injected")

        let bundleIds = try captures(#"<key>CFBundleIdentifier</key><string>([^<]+)</string>"#,
                                     in: repositoryFile("build.sh"))
        XCTAssertEqual(bundleIds, [identity, identity], "the helper and the outer bundle must both carry the id")

        let install = try repositoryFile("install.sh")
        XCTAssertEqual(try captures(#"^LABEL="([^"]+)"$"#, in: install), [identity])
        XCTAssertTrue(install.contains(#"NEW_DATA="$HOME/Library/Application Support/$LABEL""#),
                      "install.sh must move the data into the folder named by LABEL")
        XCTAssertTrue(install.contains(#""$ROOT/Tools/move-app-data.sh" "$OLD_DATA" "$NEW_DATA" "$OLD_LABEL" "$LABEL""#),
                      "install.sh must move the old data and settings to NEW_DATA and LABEL")

        XCTAssertEqual(try captures(#"^LABELS=\("([^"]+)""#, in: repositoryFile("uninstall.sh")), [identity],
                       "uninstall.sh lists the current label first")
    }

    /// The LaunchAgent listed the app under the certificate's organisation name;
    /// removing the plist retires that entry (probe row 7).
    func testInstallStartsTheAppWithoutALaunchAgent() throws {
        let install = try repositoryFile("install.sh")
        XCTAssertFalse(install.contains("<key>Label</key>"), "install.sh must not create a LaunchAgent plist")
        XCTAssertFalse(install.contains(#"cat > "$PLIST""#), "install.sh must not write to $PLIST")
        XCTAssertFalse(install.contains(#"launchctl bootstrap "$GUI" "$PLIST""#), "install.sh must not bootstrap the LaunchAgent")

        guard let rmRange = install.range(of: #"rm -f "$PLIST""#),
              let openRange = install.range(of: #"open "$DEST""#) else {
            XCTFail("install.sh must contain 'rm -f \"$PLIST\"' and 'open \"$DEST\"'")
            return
        }
        XCTAssertTrue(rmRange.upperBound <= openRange.lowerBound, "rm -f \"$PLIST\" must come before open \"$DEST\"")
    }

    func testExecutableIsOneName() throws {
        let build = try repositoryFile("build.sh")
        XCTAssertEqual(try captures(#"<key>CFBundleExecutable</key><string>([^<]+)</string>"#, in: build),
                       ["claude-desktop-helper", executable])
        XCTAssertEqual(try captures(#"^\s*cp "\$BINARY" "\$APP/Contents/MacOS/([^"]+)"$"#, in: build), [executable])
        let install = try repositoryFile("install.sh")
        XCTAssertEqual(try captures(#""\$DEST/Contents/MacOS/([^"]+)""#, in: install),
                       [executable, executable])
    }

    func testUninstallRemovesTheLoginItemBeforeTheApp() throws {
        let uninstall = try repositoryFile("uninstall.sh")
        let expectedAppAssignment = #"app="$HOME/Applications/Quota Finch.app/Contents/MacOS/\#(executable)""#
        let expectedInvocation = #""$app" --unregister-login-item"#
        guard let appAssignmentRange = uninstall.range(of: expectedAppAssignment),
              let invocationRange = uninstall.range(of: expectedInvocation),
              let rmBundleRange = uninstall.range(of: #"rm -rf "$bundle""#) else {
            XCTFail("uninstall.sh must assign the app path, invoke \"$app\" --unregister-login-item, and remove bundles")
            return
        }
        XCTAssertTrue(appAssignmentRange.upperBound <= invocationRange.lowerBound,
                      "uninstall.sh must assign app before invoking it")
        XCTAssertTrue(invocationRange.upperBound <= rmBundleRange.lowerBound,
                      "uninstall.sh must unregister the login item before deleting the bundle")
    }

    func testOnlyTheRunAppBranchBuildsTheGraph() throws {
        let mainSource = try repositoryFile("Sources/quota-finch/main.swift")

        // The string is split so that testTestsDirectoryNeverReferencesProductionGraphLiveEntryPoint does not match this file.
        let graphCall = "ProductionGraph." + "live("
        let graphCount = mainSource.components(separatedBy: graphCall).count - 1
        XCTAssertEqual(graphCount, 1, "\(graphCall) must occur exactly once in main.swift")

        let runAppBranch = "case .runApp:"
        let runAppCount = mainSource.components(separatedBy: runAppBranch).count - 1
        XCTAssertEqual(runAppCount, 1, "case .runApp: must occur exactly once in main.swift")

        guard let runAppRange = mainSource.range(of: runAppBranch),
              let graphRange = mainSource.range(of: graphCall) else {
            XCTFail("main.swift must contain both 'case .runApp:' and '\(graphCall)'")
            return
        }

        XCTAssertTrue(runAppRange.upperBound <= graphRange.lowerBound,
                      "\(graphCall) must come after case .runApp:")

        let afterRunApp = String(mainSource[runAppRange.upperBound...])
        XCTAssertNil(afterRunApp.range(of: #"case\s+\."#, options: .regularExpression),
                     "No case . may follow case .runApp:; .runApp must be the last branch")
    }

    /// Sol, F7: the test above proves the function; this proves both entry points use it. Building the graph with
    /// the default folder would write into Mark's data folder, so the source is read instead.
    func testBothGraphEntryPointsOpenTheDefaultFolderThroughOneFunction() throws {
        let graph = try repositoryFile("Sources/UsageBarRuntime/Composition/ProductionGraph.swift")
        let binding = "let baseAppSupport = storageDirectory ?? Self.defaultDataDirectory()"
        XCTAssertEqual(graph.components(separatedBy: binding).count - 1, 2,
                       "live and init must both open the default folder through defaultDataDirectory()")
        XCTAssertFalse(graph.contains(#"appendingPathComponent("dev.markma."#), "no inline folder name may remain")
    }
}
