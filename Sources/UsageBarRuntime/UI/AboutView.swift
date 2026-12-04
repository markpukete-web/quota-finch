import AppKit
import Foundation
import SwiftUI

/// About view presenting Quota Finch branding, version, and the shared finch silhouette.
public struct AboutView: View {
    public init() {}

    public var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: IconRenderer.finchTemplateImage(size: NSSize(width: 48, height: 48)))
                .foregroundColor(.primary)

            Text("Quota Finch")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(.primary)

            Text(versionText)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
        }
        .padding(24)
        .frame(width: 260, height: 160)
    }

    private var versionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        if let version, let build, !version.isEmpty, !build.isEmpty {
            return "Version \(version) (\(build))"
        }
        return "Development build"
    }
}

/// Window controller retaining the single About window instance across presentation episodes.
@MainActor
public final class AboutWindowController: NSWindowController {
    public init(appearance: NSAppearance?) {
        let window = CommandWClosingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 160),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "About Quota Finch"
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        // Keeps the reused window on the active desktop when shown; see SettingsWindowController.init (2026-09-24).
        window.collectionBehavior = [.moveToActiveSpace]
        window.contentView = NSHostingView(rootView: AboutView())
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
