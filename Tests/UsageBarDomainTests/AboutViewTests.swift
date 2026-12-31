import AppKit
import SwiftUI
import XCTest
@testable import UsageBarRuntime

/// Plan `docs/superpowers/plans/2026-12-12-about-window.md`, Tasks 1 and 2. Each fixture is a new `Test.app` folder,
/// removed after the test, so `Bundle(url:)` never returns a cached bundle from another test.
@MainActor
final class AboutViewTests: XCTestCase {
    private func bundle(_ info: [String: String], files: [String: Data] = [:]) throws -> Bundle {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("about-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let contents = root.appendingPathComponent("Test.app/Contents")
        let resources = contents.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        var plist = ["CFBundleIdentifier": "dev.markma.quota-finch.about-test", "CFBundlePackageType": "APPL"]
        plist.merge(info) { _, new in new }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        for (name, data) in files {
            try data.write(to: resources.appendingPathComponent(name))
        }
        return try XCTUnwrap(Bundle(url: root.appendingPathComponent("Test.app")))
    }

    private let release = ["CFBundleShortVersionString": "1.2.0", "CFBundleVersion": "3"]
    private let copyright = ["NSHumanReadableCopyright": "© 2026 Mark Ma"]

    private func wait(_ condition: () -> Bool, timeout: TimeInterval = 2) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    // MARK: - Task 1: what the window says

    func test_versionLine_versionBuildAndCopyright() throws {
        let b = try bundle(release.merging(copyright) { a, _ in a })
        XCTAssertEqual(AboutView.versionLine(bundle: b), "Version 1.2.0 (3)   © 2026 Mark Ma")
    }

    func test_versionLine_withoutCopyright() throws {
        XCTAssertEqual(AboutView.versionLine(bundle: try bundle(release)), "Version 1.2.0 (3)")
    }

    func test_versionLine_withoutVersionKeys() throws {
        XCTAssertEqual(AboutView.versionLine(bundle: try bundle([:])), "Development build")
        XCTAssertEqual(AboutView.versionLine(bundle: try bundle(copyright)), "Development build   © 2026 Mark Ma")
    }

    func test_versionLine_emptyBuild() throws {
        let b = try bundle(["CFBundleShortVersionString": "1.2.0", "CFBundleVersion": ""])
        XCTAssertEqual(AboutView.versionLine(bundle: b), "Development build")
    }

    /// Codex stage review: each key is checked on its own, and an empty copyright adds nothing.
    func test_versionLine_emptyOrMissingVersionAndEmptyCopyright() throws {
        let emptyVersion = try bundle(["CFBundleShortVersionString": "", "CFBundleVersion": "3"])
        XCTAssertEqual(AboutView.versionLine(bundle: emptyVersion), "Development build")
        XCTAssertEqual(AboutView.versionLine(bundle: try bundle(["CFBundleVersion": "3"])), "Development build")
        let emptyCopyright = try bundle(release.merging(["NSHumanReadableCopyright": ""]) { a, _ in a })
        XCTAssertEqual(AboutView.versionLine(bundle: emptyCopyright), "Version 1.2.0 (3)")
    }

    /// Codex plan review P4: a missing file, an unreadable one and an empty one stay distinguishable.
    func test_licenceText_missingUnreadableEmptyAndText() throws {
        XCTAssertEqual(AboutView.licenceText(bundle: try bundle([:])), AboutView.missingLicence)
        let invalid = try bundle([:], files: ["CZstd-LICENSE": Data([0xFF, 0xFE, 0xC3])])
        XCTAssertEqual(AboutView.licenceText(bundle: invalid), AboutView.unreadableLicence)
        let empty = try bundle([:], files: ["CZstd-LICENSE": Data()])
        XCTAssertEqual(AboutView.licenceText(bundle: empty), AboutView.unreadableLicence)
        let text = try bundle([:], files: ["CZstd-LICENSE": Data("licence text".utf8)])
        XCTAssertEqual(AboutView.licenceText(bundle: text), "licence text")
        XCTAssertNotEqual(AboutView.missingLicence, AboutView.unreadableLicence)
    }

    /// Codex plan review P5: the app icon needs its file, not only the key that names it.
    func test_showsAppIcon_needsTheIconResource() throws {
        let icon = ["AppIcon.icns": Data([0x69, 0x63, 0x6E, 0x73])]
        XCTAssertTrue(AboutView.showsAppIcon(bundle: try bundle(["CFBundleIconFile": "AppIcon"], files: icon)))
        XCTAssertFalse(AboutView.showsAppIcon(bundle: try bundle(["CFBundleIconFile": "AppIcon"])))
        XCTAssertFalse(AboutView.showsAppIcon(bundle: try bundle([:], files: icon)))
    }

    func test_textsAreMarksApprovedCopy() {
        XCTAssertEqual(
            AboutView.note,
            "I made Quota Finch because I plan my day around Claude's five-hour window, and the monitor I used started "
                + "a Claude session every time it checked. Quota Finch reads the numbers without spending them. It "
                + "shows Claude, Codex and Antigravity in one place. When it cannot read a number, it says so. I built "
                + "it for myself, and I share it as it is."
        )
        XCTAssertEqual(AboutView.signature, "Mark Ma")
        XCTAssertEqual(AboutView.role, "Quota Finch maker")
        XCTAssertEqual(AboutView.repositoryURL.absoluteString, "https://github.com/markpukete-web/quota-finch")
        XCTAssertEqual(AboutView.portfolioURL.absoluteString, "https://markma.dev")
    }

    // MARK: - Task 2: the window

    func test_repositoryButtonOpensTheRepository() throws {
        var opened: [URL] = []
        let controller = AboutWindowController(appearance: nil, bundle: try bundle(release)) { opened.append($0) }
        defer { controller.close() }
        controller.repositoryButton.performClick(nil)
        XCTAssertEqual(opened, [URL(string: "https://github.com/markpukete-web/quota-finch")!])
    }

    /// Plan 2026-12-31-about-portfolio-link.md. The title is checked too, because it is the address the button opens.
    func test_portfolioButtonOpensThePortfolio() throws {
        var opened: [URL] = []
        let controller = AboutWindowController(appearance: nil, bundle: try bundle(release)) { opened.append($0) }
        defer { controller.close() }
        XCTAssertEqual(controller.portfolioButton.title, "markma.dev")
        controller.portfolioButton.performClick(nil)
        XCTAssertEqual(opened, [URL(string: "https://markma.dev")!])
    }

    func test_acknowledgementsSheetAttachesAndDoneEndsIt() throws {
        let controller = AboutWindowController(appearance: nil, bundle: try bundle(release)) { _ in }
        defer { controller.close() }
        presentInvisibly(controller)
        let window = try XCTUnwrap(controller.window)
        controller.acknowledgementsButton.performClick(nil)
        XCTAssertTrue(wait { window.attachedSheet != nil }, "Acknowledgements must attach a sheet")
        let done = try XCTUnwrap(controller.doneButton)
        XCTAssertTrue(done.window === window.attachedSheet, "Done must be the attached sheet's button")
        // Once the sheet is shown, AppKit reads back an empty key for Done and holds Return as the sheet's default
        // button (measured 12 Dec 2026, macOS 26). A test process has no key window, so Return itself is checked at
        // install.
        XCTAssertTrue(window.attachedSheet?.defaultButtonCell === done.cell, "Return must press Done")
        done.performClick(nil)
        XCTAssertTrue(wait { window.attachedSheet == nil }, "Done must end the sheet")
    }

    /// Codex plan review P6: the natural height comes from a separate hosting view, not from the controller.
    func test_aboutWindowFitsItsContent() throws {
        let b = try bundle(release.merging(copyright) { a, _ in a })
        let natural = NSHostingView(rootView: AboutView(bundle: b)).fittingSize
        let controller = AboutWindowController(appearance: nil, bundle: b) { _ in }
        defer { controller.close() }
        let content = try XCTUnwrap(controller.window?.contentView)
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(content.frame.width, AboutView.width, accuracy: 0.5)
        XCTAssertEqual(natural.width, AboutView.width, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(controller.contentHostingView.frame.height, natural.height - 0.5)
        // The window's own content area, not the content view's bounds: the content view can overflow a window that is
        // too short, and AppKit grows the window only when it is shown (gate row A8, 12 Dec 2026).
        let window = try XCTUnwrap(controller.window)
        let area = NSRect(origin: .zero, size: window.contentRect(forFrameRect: window.frame).size)
        XCTAssertEqual(area.height, content.fittingSize.height, accuracy: 0.5, "the window must fit its content before it is shown")
        // Codex stage review S3: every part sits inside the window's content area, so none is clipped or left out.
        let parts: [(String, NSView)] = [
            ("content", controller.contentHostingView),
            ("Source on GitHub", controller.repositoryButton),
            ("markma.dev", controller.portfolioButton),
            ("Acknowledgements", controller.acknowledgementsButton),
        ]
        for (name, view) in parts {
            XCTAssertTrue(view.window === controller.window, "\(name) must be in the About window")
            let frame = view.convert(view.bounds, to: content)
            XCTAssertGreaterThan(frame.height, 0, "\(name) must have a height")
            XCTAssertTrue(area.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(name) must fit inside the window")
        }
    }
}
