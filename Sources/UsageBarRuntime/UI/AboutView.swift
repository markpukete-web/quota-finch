import AppKit
import Foundation
import SwiftUI

/// The About window's content, in the style of Amphetamine's About window, which Mark chose on 12 Dec 2026 (spec
/// `docs/superpowers/specs/2026-12-12-about-window-design.md`). The buttons and the sheet belong to
/// `AboutWindowController`, in AppKit, so that a test can press the real buttons (plan
/// `docs/superpowers/plans/2026-12-12-about-window.md`, Codex plan review P1 and P2).
public struct AboutView: View {
    /// The window's one width. The controller and the fit test read it, so the two cannot disagree (Codex P6).
    public static let width: CGFloat = 560

    /// Mark's own words, approved on 12 Dec 2026 as draft 1. A change here is a change to what he said.
    static let note = "I made Quota Finch because I plan my day around Claude's five-hour window, and the monitor I "
        + "used started a Claude session every time it checked. Quota Finch reads the numbers without spending them. "
        + "It shows Claude, Codex and Antigravity in one place. When it cannot read a number, it says so. I built it "
        + "for myself, and I share it as it is."
    static let signature = "Mark Ma"
    static let role = "Quota Finch maker"
    static let repositoryURL = URL(string: "https://github.com/markpukete-web/quota-finch")!
    /// Mark's portfolio. Mark, 23 Dec 2026: "I do want to put markma.dev in so people can come to my portfolio".
    static let portfolioURL = URL(string: "https://markma.dev")!

    /// The public README's "Credit" paragraph (`Tools/release/README.public.md:74-76`), as plain text. The address is
    /// text, not a link: the window opens only the repository and Mark's portfolio.
    static let codexBarCredit = "CodexBar (github.com/steipete/CodexBar), by Peter Steinberger, reads these providers "
        + "and many more, with more features. Quota Finch is narrower and stricter. It borrows from CodexBar how "
        + "Antigravity's port is found without a subprocess, and which way each provider's numbers run, remaining or used."
    /// No version number: the vendored decoder can change, and this text would then be wrong (Codex P9).
    static let zstdCredit = "The Tokens view decodes Codex's compressed session logs with the zstd decoder from "
        + "facebook/zstd (github.com/facebook/zstd). Quota Finch includes it under this licence:"

    static let missingLicence = "The zstd licence file is missing from this build."
    static let unreadableLicence = "The zstd licence file in this build could not be read."

    private let bundle: Bundle

    public init(bundle: Bundle = .main) {
        self.bundle = bundle
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 28) {
            icon
            VStack(alignment: .leading, spacing: 0) {
                Text("Quota Finch")
                    .font(.system(size: 26, weight: .bold))
                Text(Self.versionLine(bundle: bundle))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                Text(Self.note)
                    .font(.system(size: 13))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 14)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.signature)
                    Text(Self.role).foregroundStyle(.secondary)
                }
                .font(.system(size: 13))
                .padding(.top, 14)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 32)
        .padding(.top, 28)
        .padding(.bottom, 4)
        .frame(width: Self.width, alignment: .topLeading)
    }

    @ViewBuilder
    private var icon: some View {
        Group {
            if Self.showsAppIcon(bundle: bundle) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 128, height: 128)
            } else {
                Image(nsImage: IconRenderer.finchTemplateImage(size: NSSize(width: 64, height: 64)))
                    .foregroundColor(.primary)
                    .frame(width: 128, height: 128)
            }
        }
        .accessibilityLabel("Quota Finch")
    }

    /// "Version 1.2.0 (3)" from the bundle, or "Development build" when either key is missing or empty, as in a
    /// `swift build` run. The copyright follows when the bundle has one (`build.sh` writes it).
    static func versionLine(bundle: Bundle) -> String {
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let head = version.isEmpty || build.isEmpty ? "Development build" : "Version \(version) (\(build))"
        guard let copyright = bundle.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String,
              !copyright.isEmpty else { return head }
        return "\(head)   \(copyright)"
    }

    /// The zstd licence that `build.sh` copies into the app. A missing file and an unreadable or empty one say
    /// different things, so a blank box never stands in for either (Codex P4).
    static func licenceText(bundle: Bundle) -> String {
        guard let url = bundle.url(forResource: "CZstd-LICENSE", withExtension: nil) else { return missingLicence }
        guard let data = try? Data(contentsOf: url), !data.isEmpty,
              let text = String(data: data, encoding: .utf8) else { return unreadableLicence }
        return text
    }

    /// True only when the bundle names an icon file and that file is in it. `build.sh` writes both `AppIcon.icns` and
    /// `Assets.car`, and macOS draws the icon from them (Codex P5). A `swift build` run or the probe has neither.
    static func showsAppIcon(bundle: Bundle) -> Bool {
        guard let name = bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String, !name.isEmpty else {
            return false
        }
        let base = (name as NSString).deletingPathExtension
        return bundle.url(forResource: base, withExtension: "icns") != nil
    }
}

/// The Acknowledgements sheet's text: the CodexBar credit and the zstd licence, which its BSD terms require to ship
/// with the app.
public struct AcknowledgementsView: View {
    /// The whole sheet, the Done row included. 540 points holds the licence's longest line, 80 characters, at 10-point
    /// monospace, so the file's own line breaks stand (first render, 12 Dec 2026: at 480 points its lines wrapped twice).
    public static let size = NSSize(width: 540, height: 460)
    static let doneRowHeight: CGFloat = 52

    let licence: String

    public init(licence: String) {
        self.licence = licence
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Acknowledgements")
                    .font(.system(size: 15, weight: .bold))
                Text("CodexBar")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.top, 4)
                Text(AboutView.codexBarCredit)
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                Text("zstd")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.top, 4)
                Text(AboutView.zstdCredit)
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                Text(licence)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: Self.size.width, height: Self.size.height - Self.doneRowHeight)
    }
}

/// Keeps the one About window across openings. It owns the three buttons and the Acknowledgements sheet (Codex plan
/// review P1 and P2). There is no close hook for the sheet. On macOS 26, on 12 Dec 2026, `performClose`, the route of
/// Command-W in `CommandWClosingWindow`, left About open while the sheet was attached, so a reopened About had no old
/// sheet. `testAboutWithSheetOpenStaysOpenUntilDone` pins that. The install check covers Command-W and Return pressed
/// with the sheet in front.
@MainActor
public final class AboutWindowController: NSWindowController {
    let contentHostingView: NSHostingView<AboutView>
    let repositoryButton = NSButton(title: "Source on GitHub", target: nil, action: nil)
    /// The title is the address it opens, because the spec allows no words in Mark's voice that Mark did not approve.
    let portfolioButton = NSButton(title: "markma.dev", target: nil, action: nil)
    let acknowledgementsButton = NSButton(title: "Acknowledgements", target: nil, action: nil)
    /// The open sheet's Done button, for tests. Nil while no sheet is open.
    private(set) var doneButton: NSButton?

    private let bundle: Bundle
    private let open: @MainActor (URL) -> Void

    public init(
        appearance: NSAppearance?,
        bundle: Bundle = .main,
        open: @escaping @MainActor (URL) -> Void = AboutWindowController.openInBrowser
    ) {
        self.bundle = bundle
        self.open = open
        contentHostingView = NSHostingView(rootView: AboutView(bundle: bundle))

        let separator = NSBox()
        separator.boxType = .separator
        let buttons = NSStackView(views: [repositoryButton, portfolioButton, acknowledgementsButton])
        buttons.spacing = 12
        let stack = NSStackView(views: [contentHostingView, separator, buttons])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 18
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 22, right: 0)
        separator.widthAnchor.constraint(equalToConstant: AboutView.width - 64).isActive = true

        let window = CommandWClosingWindow(
            contentRect: NSRect(x: 0, y: 0, width: AboutView.width, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "About Quota Finch"
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        // Keeps the reused window on the active desktop when shown; see SettingsWindowController.init (2026-09-24).
        window.collectionBehavior = [.moveToActiveSpace]
        window.contentView = stack
        // The window takes its content's size before center() places it. A window left too short grows to fit only when
        // it is shown, from the top edge down, so it would sit about 95 points low (measured 12 Dec 2026, macOS 26).
        window.setContentSize(stack.fittingSize)
        window.center()
        super.init(window: window)
        repositoryButton.target = self
        repositoryButton.action = #selector(openRepository)
        portfolioButton.target = self
        portfolioButton.action = #selector(openPortfolio)
        acknowledgementsButton.target = self
        acknowledgementsButton.action = #selector(showAcknowledgements)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The file's one browser open, allowed in `ForbiddenOperationTests` and held to one by
    /// `testAboutViewContainsExactlyOneWorkspaceOpen`.
    public static func openInBrowser(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    @objc func openRepository() {
        open(AboutView.repositoryURL)
    }

    @objc func openPortfolio() {
        open(AboutView.portfolioURL)
    }

    @objc func showAcknowledgements() {
        guard let window, window.attachedSheet == nil else { return }
        let (sheet, done) = Self.makeAcknowledgementsSheet(licence: AboutView.licenceText(bundle: bundle))
        done.target = self
        done.action = #selector(endAcknowledgements)
        doneButton = done
        window.beginSheet(sheet)
    }

    @objc func endAcknowledgements() {
        doneButton = nil
        guard let window, let sheet = window.attachedSheet else { return }
        window.endSheet(sheet)
    }

    /// The sheet window and its Done button (Return). The render probe draws the same window (Codex P8).
    static func makeAcknowledgementsSheet(licence: String) -> (NSWindow, NSButton) {
        let done = NSButton(title: "Done", target: nil, action: nil)
        done.keyEquivalent = "\r"
        let text = NSHostingView(rootView: AcknowledgementsView(licence: licence))
        let content = NSView(frame: NSRect(origin: .zero, size: AcknowledgementsView.size))
        for view in [text, done] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: content.topAnchor),
            text.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            text.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            done.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            done.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        let sheet = NSWindow(
            contentRect: NSRect(origin: .zero, size: AcknowledgementsView.size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        sheet.isReleasedWhenClosed = false
        sheet.contentView = content
        return (sheet, done)
    }
}
