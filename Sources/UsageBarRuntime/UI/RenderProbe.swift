import AppKit
import Foundation
import os
import SwiftUI
import UsageBarDomain
import UsageBarProviders

@MainActor
public enum RenderProbe {
    public static let fixedTimestamp: TimeInterval = 1_700_000_000

    public static func run(directory: String, includeHistory: Bool = true) {
        let targetURL = URL(fileURLWithPath: directory)
        do {
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
        } catch {
            FileHandle.standardError.write(Data("probe: failed to create directory \(directory): \(error)\n".utf8))
            return
        }

        let darkAppearance = NSAppearance(named: .darkAqua) ?? NSAppearance(named: .vibrantDark)!
        let lightAppearance = NSAppearance(named: .aqua) ?? NSAppearance(named: .vibrantLight)!

        let darkMenuGround = NSColor(red: 0.14, green: 0.14, blue: 0.16, alpha: 1.0)
        let lightMenuGround = NSColor(red: 0.92, green: 0.92, blue: 0.94, alpha: 1.0)

        let darkPopoverGround = Color(red: 0.14, green: 0.14, blue: 0.16)
        let lightPopoverGround = Color(red: 0.96, green: 0.96, blue: 0.97)

        // 1. Finch menu icon scenarios (dark/light, 1x/2x)
        let iconScenarios: [(String, NSAppearance, CGFloat, NSColor)] = [
            ("icon_finch_template-dark-1x.png", darkAppearance, 1.0, darkMenuGround),
            ("icon_finch_template-dark-2x.png", darkAppearance, 2.0, darkMenuGround),
            ("icon_finch_template-light-1x.png", lightAppearance, 1.0, lightMenuGround),
            ("icon_finch_template-light-2x.png", lightAppearance, 2.0, lightMenuGround)
        ]
        // The icon attention states (plan 2026-12-12, Task 5), drawn beside the plain finch at each appearance and scale.
        var attentionScenarios: [(String, NSAppearance, CGFloat, NSColor, IconRenderer.Badge?, Bool)] = []
        for (state, badge, dimmed) in [("low", IconRenderer.Badge.low, false), ("exhausted", .exhausted, false), ("dimmed", nil, true)] {
            for (appearanceName, app, ground) in [("dark", darkAppearance, darkMenuGround), ("light", lightAppearance, lightMenuGround)] {
                for scale in [1.0, 2.0] as [CGFloat] {
                    attentionScenarios.append(("icon_attention_\(state)-\(appearanceName)-\(Int(scale))x.png", app, scale, ground, badge, dimmed))
                }
            }
        }
        let allIconScenarios = iconScenarios.map { ($0.0, $0.1, $0.2, $0.3, IconRenderer.Badge?.none, false) } + attentionScenarios
        for (filename, app, scale, ground, badge, dimmed) in allIconScenarios {
            if let pngData = renderFinchMenuIconToPNG(
                appearance: app, scaleFactor: scale, groundColor: ground, badge: badge, dimmed: dimmed
            ) {
                let fileURL = targetURL.appendingPathComponent(filename)
                do {
                    try pngData.write(to: fileURL)
                    print("wrote \(fileURL.path)")
                } catch {
                    FileHandle.standardError.write(Data("probe: could not write \(filename): \(error)\n".utf8))
                }
            } else {
                FileHandle.standardError.write(Data("probe: could not render finch menu icon \(filename)\n".utf8))
            }
        }

        func save(_ pngData: Data?, as filename: String) {
            guard let pngData else {
                FileHandle.standardError.write(Data("probe: could not render \(filename)\n".utf8))
                return
            }
            let fileURL = targetURL.appendingPathComponent(filename)
            do {
                try pngData.write(to: fileURL)
                print("wrote \(fileURL.path)")
            } catch {
                FileHandle.standardError.write(Data("probe: could not write \(filename): \(error)\n".utf8))
            }
        }

        // 2. The About window. The probe is not the app and has no app icon, so it draws the finch. With
        // QUOTA_FINCH_APP naming a built app, it also draws the window as that app does: the purple app icon, the
        // version line and the copyright. Mark asked for the purple icon on 12 Dec 2026, from a finch render.
        var aboutBundles: [(String, Bundle)] = [("about", .main)]
        if let path = ProcessInfo.processInfo.environment["QUOTA_FINCH_APP"] {
            if let app = Bundle(path: path), let icon = app.image(forResource: "AppIcon") {
                NSApplication.shared.applicationIconImage = icon
                aboutBundles.append(("about-app", app))
            } else {
                FileHandle.standardError.write(Data("probe: no app icon in QUOTA_FINCH_APP \(path)\n".utf8))
            }
        }
        for (baseName, bundle) in aboutBundles {
            for (suffix, app) in [("dark", darkAppearance), ("light", lightAppearance)] {
                save(renderAboutViewToPNG(appearance: app, bundle: bundle), as: "\(baseName)-\(suffix).png")
            }
        }

        // 2b. The Acknowledgements sheet, with the licence from the repository when the run's folder holds it, and with
        // the missing-file message (plan 2026-12-12-about-window.md, Task 3).
        let licenceURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Sources/CZstd/LICENSE")
        var licences: [(String, String)] = [("about-acknowledgements-missing", AboutView.missingLicence)]
        if let text = try? String(contentsOf: licenceURL, encoding: .utf8) {
            licences.insert(("about-acknowledgements", text), at: 0)
        } else {
            FileHandle.standardError.write(Data("probe: no Sources/CZstd/LICENSE here, so only the missing-file sheet\n".utf8))
        }
        for (baseName, licence) in licences {
            for (suffix, app) in [("dark", darkAppearance), ("light", lightAppearance)] {
                save(renderAcknowledgementsToPNG(licence: licence, appearance: app), as: "\(baseName)-\(suffix).png")
            }
        }

        // 3. Popover scenarios
        let popoverScenarios = makeConfiguredPopoverScenarios() + makeTokensPopoverScenarios(directory: targetURL)
            + (includeHistory ? makeHistoryPopoverScenarios() : [])
        for scenario in popoverScenarios {
            let baseName = scenario.filename.hasSuffix(".png") ? String(scenario.filename.dropLast(4)) : scenario.filename

            // Dark variant
            let darkAppearanceToUse = scenario.appearanceOverride ?? darkAppearance
            let isDarkTheme = (darkAppearanceToUse.bestMatch(from: [.darkAqua, .aqua]) ?? .darkAqua) == .darkAqua
            let darkBg = isDarkTheme ? darkPopoverGround : lightPopoverGround
            let darkScheme: ColorScheme = isDarkTheme ? .dark : .light
            let darkFile = "\(baseName)-dark.png"
            let historyCostScenario = ["popover_history_30d", "popover_history_30d_all_lines"].contains(baseName) ? baseName : nil
            if let darkPNG = renderPopoverViewToPNG(scenario.view, appearance: darkAppearanceToUse, backgroundColor: darkBg, colorScheme: darkScheme, scrollToBottom: scenario.scrollToBottom, historyRenderCostScenario: historyCostScenario) {
                let fileURL = targetURL.appendingPathComponent(darkFile)
                do {
                    try darkPNG.write(to: fileURL)
                    print("wrote \(fileURL.path)")
                } catch {
                    FileHandle.standardError.write(Data("probe: could not write \(darkFile): \(error)\n".utf8))
                }
            } else {
                FileHandle.standardError.write(Data("probe: could not render popover scenario \(darkFile)\n".utf8))
            }

            // Light variant
            let lightAppearanceToUse = scenario.appearanceOverride ?? lightAppearance
            let isLightTheme = (lightAppearanceToUse.bestMatch(from: [.darkAqua, .aqua]) ?? .darkAqua) == .darkAqua
            let lightBg = isLightTheme ? darkPopoverGround : lightPopoverGround
            let lightScheme: ColorScheme = isLightTheme ? .dark : .light
            let lightFile = "\(baseName)-light.png"
            if let lightPNG = renderPopoverViewToPNG(scenario.view, appearance: lightAppearanceToUse, backgroundColor: lightBg, colorScheme: lightScheme, scrollToBottom: scenario.scrollToBottom, historyRenderCostScenario: historyCostScenario) {
                let fileURL = targetURL.appendingPathComponent(lightFile)
                do {
                    try lightPNG.write(to: fileURL)
                    print("wrote \(fileURL.path)")
                } catch {
                    FileHandle.standardError.write(Data("probe: could not write \(lightFile): \(error)\n".utf8))
                }
            } else {
                FileHandle.standardError.write(Data("probe: could not render popover scenario \(lightFile)\n".utf8))
            }
        }

        // 4. Settings scenarios (dark/light for each of the 5 panes)
        let settingsScenarios = makeConfiguredSettingsScenarios()
        for scenario in settingsScenarios {
            let baseName = scenario.filename.hasSuffix(".png") ? String(scenario.filename.dropLast(4)) : scenario.filename

            // Dark variant
            let darkFile = "\(baseName)-dark.png"
            if let darkPNG = renderSettingsPaneToPNG(view: scenario.view, appearance: darkAppearance, backgroundColor: darkPopoverGround, colorScheme: .dark) {
                let fileURL = targetURL.appendingPathComponent(darkFile)
                do {
                    try darkPNG.write(to: fileURL)
                    print("wrote \(fileURL.path)")
                } catch {
                    FileHandle.standardError.write(Data("probe: could not write \(darkFile): \(error)\n".utf8))
                }
            } else {
                FileHandle.standardError.write(Data("probe: could not render settings scenario \(darkFile)\n".utf8))
            }

            // Light variant
            let lightFile = "\(baseName)-light.png"
            if let lightPNG = renderSettingsPaneToPNG(view: scenario.view, appearance: lightAppearance, backgroundColor: lightPopoverGround, colorScheme: .light) {
                let fileURL = targetURL.appendingPathComponent(lightFile)
                do {
                    try lightPNG.write(to: fileURL)
                    print("wrote \(fileURL.path)")
                } catch {
                    FileHandle.standardError.write(Data("probe: could not write \(lightFile): \(error)\n".utf8))
                }
            } else {
                FileHandle.standardError.write(Data("probe: could not render settings scenario \(lightFile)\n".utf8))
            }
        }

        // 5. History window scenarios (dark/light)
        if includeHistory {
            let historyWindowScenarios = buildHistoryWindowScenarios()
            for scenario in historyWindowScenarios {
                let baseName = scenario.filename.hasSuffix(".png") ? String(scenario.filename.dropLast(4)) : scenario.filename
                let notes: [String]
                if let statusItem = scenario.statusItem, case .loaded(let h) = statusItem.windowHistory.state {
                    notes = HistoryPresentation.notes(for: h)
                } else {
                    notes = []
                }
                let providerStr = scenario.statusItem?.historyWindowProvider?.rawValue ?? "none"
                let sizeStr = "\(Int(scenario.size.width))x\(Int(scenario.size.height))"

                // Dark variant
                let darkFile = "\(baseName)-dark.png"
                print("probe: file=\(darkFile), fixture=\(scenario.fixture), provider=\(providerStr), span=\(scenario.span), size=\(sizeStr), notes=\(notes)")
                if let darkPNG = renderHistoryWindowToPNG(view: scenario.view, appearance: darkAppearance, backgroundColor: darkPopoverGround, colorScheme: .dark, size: scenario.size) {
                    let fileURL = targetURL.appendingPathComponent(darkFile)
                    do {
                        try darkPNG.write(to: fileURL)
                        print("wrote \(fileURL.path)")
                    } catch {
                        FileHandle.standardError.write(Data("probe: could not write \(darkFile): \(error)\n".utf8))
                    }
                } else {
                    FileHandle.standardError.write(Data("probe: could not render history window scenario \(darkFile)\n".utf8))
                }

                // Light variant
                let lightFile = "\(baseName)-light.png"
                print("probe: file=\(lightFile), fixture=\(scenario.fixture), provider=\(providerStr), span=\(scenario.span), size=\(sizeStr), notes=\(notes)")
                if let lightPNG = renderHistoryWindowToPNG(view: scenario.view, appearance: lightAppearance, backgroundColor: lightPopoverGround, colorScheme: .light, size: scenario.size) {
                    let fileURL = targetURL.appendingPathComponent(lightFile)
                    do {
                        try lightPNG.write(to: fileURL)
                        print("wrote \(fileURL.path)")
                    } catch {
                        FileHandle.standardError.write(Data("probe: could not write \(lightFile): \(error)\n".utf8))
                    }
                } else {
                    FileHandle.standardError.write(Data("probe: could not render history window scenario \(lightFile)\n".utf8))
                }
            }

            // 6. History window host scenarios (dark/light)
            let hostScenarios: [(filename: String, fixture: String, span: HistorySpan, contentSize: CGSize?)] = [
                ("history_window_unknown_provider_host_min", "history_window_unknown_provider", .day, CGSize(width: 600, height: 250)),
                ("history_window_worst_case_host_min", "history_window_worst_case", .month, CGSize(width: 600, height: 250)),
                ("history_window_30d_host_min", "history_window_30d", .month, CGSize(width: 600, height: 250)),
                ("history_window_30d_host_default", "history_window_30d", .month, nil),
                ("history_window_days_host_min", "history_window_days", .month, CGSize(width: 600, height: 250))
            ]

            let hostNow = fixtureCapturedAt
            for scenario in hostScenarios {
                let darkFile = "\(scenario.filename)-dark.png"
                let (_, darkStatusItem) = makeHistoryWindow(now: hostNow, span: scenario.span, scenario: scenario.fixture)
                print("probe: host file=\(darkFile), fixture=\(scenario.fixture), span=\(scenario.span), requestedSize=\(String(describing: scenario.contentSize))")
                if let darkPNG = renderHistoryWindowHostToPNG(model: darkStatusItem, appearance: darkAppearance, contentSize: scenario.contentSize) {
                    let fileURL = targetURL.appendingPathComponent(darkFile)
                    do {
                        try darkPNG.write(to: fileURL)
                        print("wrote \(fileURL.path)")
                    } catch {
                        FileHandle.standardError.write(Data("probe: could not write \(darkFile): \(error)\n".utf8))
                    }
                } else {
                    FileHandle.standardError.write(Data("probe: could not render host scenario \(darkFile)\n".utf8))
                }

                let lightFile = "\(scenario.filename)-light.png"
                let (_, lightStatusItem) = makeHistoryWindow(now: hostNow, span: scenario.span, scenario: scenario.fixture)
                print("probe: host file=\(lightFile), fixture=\(scenario.fixture), span=\(scenario.span), requestedSize=\(String(describing: scenario.contentSize))")
                if let lightPNG = renderHistoryWindowHostToPNG(model: lightStatusItem, appearance: lightAppearance, contentSize: scenario.contentSize) {
                    let fileURL = targetURL.appendingPathComponent(lightFile)
                    do {
                        try lightPNG.write(to: fileURL)
                        print("wrote \(fileURL.path)")
                    } catch {
                        FileHandle.standardError.write(Data("probe: could not write \(lightFile): \(error)\n".utf8))
                    }
                } else {
                    FileHandle.standardError.write(Data("probe: could not render host scenario \(lightFile)\n".utf8))
                }
            }
        }
    }

    public static func renderFinchMenuIconToPNG(
        appearance: NSAppearance = NSAppearance(named: .darkAqua)!,
        scaleFactor: CGFloat = 1.0,
        groundColor: NSColor? = nil,
        badge: IconRenderer.Badge? = nil,
        dimmed: Bool = false
    ) -> Data? {
        let isDark = (appearance.bestMatch(from: [.darkAqua, .aqua]) ?? .darkAqua) == .darkAqua
        let resolvedGround = groundColor ?? (isDark
            ? NSColor(red: 0.14, green: 0.14, blue: 0.16, alpha: 1.0)
            : NSColor(red: 0.92, green: 0.92, blue: 0.94, alpha: 1.0))

        let logicalSize = NSSize(width: 18, height: 18)
        let pixelWidth = Int(logicalSize.width * scaleFactor)
        let pixelHeight = Int(logicalSize.height * scaleFactor)

        guard let bitmapRep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelWidth,
            pixelsHigh: pixelHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        bitmapRep.size = logicalSize

        let context = NSGraphicsContext(bitmapImageRep: bitmapRep)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context

        appearance.performAsCurrentDrawingAppearance {
            resolvedGround.setFill()
            NSBezierPath(rect: NSRect(origin: .zero, size: logicalSize)).fill()

            // A flat render cannot show the bar's own dimming (`appearsDisabled`). The real-bar probe on 12 Dec 2026
            // found it the same as the template drawn at 35% ink, so the dimmed render draws that.
            let tintColor: NSColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(dimmed ? 0.35 : 1)
            IconRenderer.drawFinch(in: NSRect(origin: .zero, size: logicalSize), color: tintColor)
            if let badge {
                IconRenderer.badgeImage(badge).draw(in: NSRect(origin: .zero, size: logicalSize))
            }
        }

        NSGraphicsContext.restoreGraphicsState()
        return bitmapRep.representation(using: .png, properties: [:])
    }

    /// The About window's content view as the app builds it: the SwiftUI content, the divider and the AppKit buttons
    /// (plan 2026-12-12-about-window.md, Task 3).
    public static func renderAboutViewToPNG(appearance: NSAppearance, bundle: Bundle = .main) -> Data? {
        let controller = AboutWindowController(appearance: appearance, bundle: bundle) { _ in }
        defer { controller.close() }
        guard let view = controller.window?.contentView else { return nil }
        return renderWindowContentToPNG(view, appearance: appearance)
    }

    /// The Acknowledgements sheet at its real size, from the same function the window uses (Codex plan review P8).
    public static func renderAcknowledgementsToPNG(licence: String, appearance: NSAppearance) -> Data? {
        let (sheet, _) = AboutWindowController.makeAcknowledgementsSheet(licence: licence)
        sheet.appearance = appearance
        defer { sheet.close() }
        guard let view = sheet.contentView else { return nil }
        return renderWindowContentToPNG(view, appearance: appearance)
    }

    private static func renderWindowContentToPNG(_ view: NSView, appearance: NSAppearance) -> Data? {
        var pngData: Data?
        appearance.performAsCurrentDrawingAppearance {
            view.appearance = appearance
            view.layoutSubtreeIfNeeded()
            view.window?.displayIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            // The window, not its content view, draws the background. Paint it first, or a dark render is white text on
            // nothing (first About render, 12 Dec 2026).
            guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            NSColor.windowBackgroundColor.setFill()
            view.bounds.fill()
            NSGraphicsContext.restoreGraphicsState()
            view.cacheDisplay(in: view.bounds, to: rep)
            pngData = rep.representation(using: .png, properties: [:])
        }
        return pngData
    }

    public static func renderSettingsPaneToPNG<V: View>(
        view: V,
        appearance: NSAppearance = NSAppearance(named: .darkAqua)!,
        backgroundColor: Color? = nil,
        colorScheme: ColorScheme? = nil
    ) -> Data? {
        let isDark = (appearance.bestMatch(from: [.darkAqua, .aqua]) ?? .darkAqua) == .darkAqua
        let resolvedBg = backgroundColor ?? (isDark
            ? Color(red: 0.14, green: 0.14, blue: 0.16)
            : Color(red: 0.96, green: 0.96, blue: 0.97))
        let resolvedScheme = colorScheme ?? (isDark ? .dark : .light)

        var pngData: Data?
        appearance.performAsCurrentDrawingAppearance {
            let themedView = view
                .frame(width: 720)
                .background(resolvedBg)
                .environment(\.colorScheme, resolvedScheme)

            let hostingView = NSHostingView(rootView: themedView)
            hostingView.appearance = appearance
            let targetSize = hostingView.fittingSize
            // The Settings window is 720 × 500 (v1.3, 4 Nov 2026). A taller pane renders in full so the probe shows
            // what scrolls below the fold.
            let width: CGFloat = 720
            let height = max(500, targetSize.height)
            hostingView.frame = NSRect(x: 0, y: 0, width: width, height: height)

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.contentView = hostingView
            hostingView.layoutSubtreeIfNeeded()
            window.displayIfNeeded()

            guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) else {
                return
            }
            appearance.performAsCurrentDrawingAppearance {
                hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
            }
            pngData = rep.representation(using: .png, properties: [:])
        }
        return pngData
    }

    public static func renderHistoryWindowToPNG<V: View>(
        view: V,
        appearance: NSAppearance = NSAppearance(named: .darkAqua)!,
        backgroundColor: Color? = nil,
        colorScheme: ColorScheme? = nil,
        size: CGSize = CGSize(width: 760, height: 500)
    ) -> Data? {
        let isDark = (appearance.bestMatch(from: [.darkAqua, .aqua]) ?? .darkAqua) == .darkAqua
        let resolvedBg = backgroundColor ?? (isDark
            ? Color(red: 0.14, green: 0.14, blue: 0.16)
            : Color(red: 0.96, green: 0.96, blue: 0.97))
        let resolvedScheme = colorScheme ?? (isDark ? .dark : .light)

        var pngData: Data?
        appearance.performAsCurrentDrawingAppearance {
            let themedView = view
                .frame(width: size.width, height: size.height)
                .background(resolvedBg)
                .environment(\.colorScheme, resolvedScheme)

            let hostingView = NSHostingView(rootView: themedView)
            hostingView.appearance = appearance
            // Without sceneBridgingOptions = [], the offscreen window gets a toolbar
            // and history_window_30d_tall differs under cmp (measured in Task 5 Step 1).
            hostingView.sceneBridgingOptions = []
            let width: CGFloat = size.width
            let height: CGFloat = size.height
            hostingView.frame = NSRect(x: 0, y: 0, width: width, height: height)

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.contentView = hostingView
            hostingView.layoutSubtreeIfNeeded()
            window.displayIfNeeded()

            guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) else {
                return
            }
            appearance.performAsCurrentDrawingAppearance {
                hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
            }
            pngData = rep.representation(using: .png, properties: [:])
        }
        return pngData
    }

    public static func renderHistoryWindowHostToPNG(
        model: CoordinatorStatusItem,
        appearance: NSAppearance = NSAppearance(named: .darkAqua)!,
        contentSize: CGSize? = nil
    ) -> Data? {
        NSApplication.shared.setActivationPolicy(.accessory)
        let controller = HistoryWindowController(model: model, appearance: appearance)
        guard let window = controller.window, let contentView = window.contentView else {
            return nil
        }
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)

        if let contentSize = contentSize {
            window.setContentSize(contentSize)
        }

        RunLoop.main.run(until: Date().addingTimeInterval(0.5))

        func allSplitViews(in view: NSView) -> [NSSplitView] {
            var splits: [NSSplitView] = []
            if let split = view as? NSSplitView {
                splits.append(split)
            }
            for sub in view.subviews {
                splits.append(contentsOf: allSplitViews(in: sub))
            }
            return splits
        }

        let splits = allSplitViews(in: contentView)
        let arrangedWidths = splits.map { $0.arrangedSubviews.map { $0.frame.width } }
        print("probe host: settled size=\(contentView.frame.size), split views arranged widths=\(arrangedWidths)")

        let targetView = contentView.superview ?? contentView

        func findScrollPockets(in view: NSView) -> [(name: String, top: CGFloat, height: CGFloat, frame: NSRect)] {
            var pockets: [(String, CGFloat, CGFloat, NSRect)] = []
            let className = NSStringFromClass(type(of: view))
            if className.contains("ScrollPocket") {
                let r = view.convert(view.bounds, to: nil)
                let top = window.frame.height - r.maxY
                pockets.append((className, top, r.height, r))
            }
            for sub in view.subviews {
                pockets.append(contentsOf: findScrollPockets(in: sub))
            }
            return pockets
        }

        let pockets = findScrollPockets(in: targetView)
        for p in pockets {
            print("probe host scroll pocket: \(p.name) top=\(p.top) height=\(p.height) frame=\(p.frame) contentLayoutRect=\(window.contentLayoutRect)")
        }
        if pockets.isEmpty {
            print("probe host scroll pocket: none found, contentLayoutRect=\(window.contentLayoutRect)")
        }

        var pngData: Data?
        appearance.performAsCurrentDrawingAppearance {
            targetView.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            guard let rep = targetView.bitmapImageRepForCachingDisplay(in: targetView.bounds) else {
                return
            }
            targetView.cacheDisplay(in: targetView.bounds, to: rep)
            pngData = rep.representation(using: .png, properties: [:])
        }

        window.orderOut(nil)
        controller.close()
        return pngData
    }

    public static func findScrollView(in view: NSView) -> NSScrollView? {
        if let sv = view as? NSScrollView {
            return sv
        }
        for sub in view.subviews {
            if let found = findScrollView(in: sub) {
                return found
            }
        }
        return nil
    }

    public static func renderPopoverViewToPNG(
        _ view: SingleProviderPopoverView,
        appearance: NSAppearance = NSAppearance(named: .darkAqua)!,
        backgroundColor: Color? = nil,
        colorScheme: ColorScheme? = nil,
        scrollToBottom: Bool = false,
        historyRenderCostScenario: String? = nil
    ) -> Data? {
        let isDark = (appearance.bestMatch(from: [.darkAqua, .aqua]) ?? .darkAqua) == .darkAqua
        let resolvedBg = backgroundColor ?? (isDark
            ? Color(red: 0.14, green: 0.14, blue: 0.16)
            : Color(red: 0.96, green: 0.96, blue: 0.97))
        let resolvedScheme = colorScheme ?? (isDark ? .dark : .light)

        var pngData: Data?
        appearance.performAsCurrentDrawingAppearance {
            let themedView = view
                .background(resolvedBg)
                .environment(\.colorScheme, resolvedScheme)

            // Note: SwiftUI ImageRenderer does not rasterize AppKit LinkButtonStyle controls
            // in headless CLI mode (rendering missing asset badges). We render via NSHostingView
            // cacheDisplay to faithfully preserve production link buttons with their accent color.
            let hostingView = NSHostingView(rootView: themedView)
            hostingView.appearance = appearance
            let targetSize = hostingView.fittingSize
            let width = max(420, targetSize.width)
            let height = max(100, targetSize.height)
            hostingView.frame = NSRect(x: 0, y: 0, width: width, height: height)

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.contentView = hostingView
            let layoutStart = DispatchTime.now().uptimeNanoseconds
            hostingView.layoutSubtreeIfNeeded()
            let layoutMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - layoutStart) / 1_000_000
            window.displayIfNeeded()

            if scrollToBottom, let scrollView = findScrollView(in: hostingView), let docView = scrollView.documentView {
                docView.layoutSubtreeIfNeeded()
                let clipView = scrollView.contentView
                let maxY = max(0, docView.frame.height - clipView.bounds.height)
                clipView.scroll(to: NSPoint(x: 0, y: maxY))
                scrollView.reflectScrolledClipView(clipView)
                window.displayIfNeeded()
            }

            guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) else {
                return
            }
            appearance.performAsCurrentDrawingAppearance {
                let cacheDisplayStart = DispatchTime.now().uptimeNanoseconds
                hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
                if let historyRenderCostScenario {
                    let cacheDisplayMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - cacheDisplayStart) / 1_000_000
                    let pointCount = historyChartPointCount(in: view)
                    let appearanceName = isDark ? "dark" : "light"
                    let run = ProcessInfo.processInfo.environment["HISTORY_COST_RUN"] ?? "unset"
                    print("history-render-cost run=\(run) scenario=\(historyRenderCostScenario) appearance=\(appearanceName) layout_ms=\(String(format: "%.3f", layoutMilliseconds)) cacheDisplay_ms=\(String(format: "%.3f", cacheDisplayMilliseconds)) chart_points=\(pointCount)")
                }
            }
            pngData = rep.representation(using: .png, properties: [:])
        }
        return pngData
    }

    private static func historyChartPointCount(in view: SingleProviderPopoverView) -> Int {
        guard case .loaded(let history) = view.model.popoverHistory.state else { return 0 }
        return history.providers.reduce(0) { total, provider in
            let lines = view.model.includesSessionLinesAtThirtyDaysForProbe
                ? provider.lines
                : HistoryPresentation.chartLines(for: provider, span: history.span).lines
            return total + lines.reduce(0) { lineTotal, line in
                lineTotal + line.segments.reduce(0) { $0 + $1.count }
            }
        }
    }

    // MARK: - Status item probe (icon attention plan 2026-12-12, Task 4b)

    /// Puts one real `CoordinatorStatusItem` per state on the system menu bar, prints each button's frame on screen
    /// and where its badge sits, opens the last item's popover halfway through so its highlighted button can be
    /// captured, and quits after `seconds`. It reads nothing: observation and the timer are off, and the closed
    /// automatic-read gate refuses the poll that opening the popover asks for, so no reader is called (Codex stage
    /// review C5).
    @MainActor
    public static func runStatusItemProbe(seconds: Double, states: [String]) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let now = Date()
        var items: [(String, CoordinatorStatusItem)] = []
        for name in states {
            let registry = makeRegistry(pinned: [.claude], onlyPinnedReaders: true)
            let coordinator = try! UsageCoordinator(
                registry: registry,
                stateStore: InMemoryProviderStateStore(),
                snapshotStore: InMemoryProviderSnapshotStore(),
                wallClock: SystemWallClock(),
                sleeper: SystemSleeper(),
                diagnostics: RecordingDiagnostics(),
                automaticReadsAllowed: { false }
            )
            let item = CoordinatorStatusItem(
                coordinator: coordinator,
                registry: registry,
                notificationCenter: NotificationCenter(),
                appNotificationCenter: NotificationCenter(),
                createStatusItem: true,
                startTimer: false,
                startObservation: false
            )
            item.updateUI(states: [.claude: statusItemProbeState(name, now: now)])
            items.append((name, item))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            for (name, item) in items {
                guard let button = item.statusItem?.button, let window = button.window else { continue }
                let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
                let label = button.accessibilityLabel() ?? ""
                print("\(name): button x=\(Int(frame.minX)) y=\(Int(frame.minY)) w=\(Int(frame.width)) h=\(Int(frame.height)) "
                      + "badge centre x=\(String(format: "%.1f", frame.midX + 5.3)) dimmed=\(button.appearsDisabled) label=\(label)")
            }
            fflush(stdout)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds / 2) {
            guard let (name, item) = items.last, let button = item.statusItem?.button else {
                print("no button to click")
                fflush(stdout)
                return
            }
            button.performClick(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                print("clicked \(name): popover shown=\(item.popover?.isShown ?? false)")
                fflush(stdout)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            withExtendedLifetime(items) { NSApp.terminate(nil) }
        }
        app.run()
    }

    private static func statusItemProbeState(_ name: String, now: Date) -> ProviderState {
        let descriptor = ClaudeUsageReader.defaultDescriptor
        let pool = descriptor.presentation.corePool!
        let used: Double = ["low": 90, "exhausted": 100][name] ?? 40
        let window = UsageWindow(
            id: try! WindowID(validating: "claude.five-hour"),
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try! Percentage(used: used),
            resetsAt: now.addingTimeInterval(3_600),
            length: 5 * 60 * 60
        )
        let snapshot = ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(windows: [window], pools: [QuotaPoolInfo(pool: pool, displayName: "Claude subscription")]),
            source: descriptor.source,
            sourceDisplayName: descriptor.sourceDisplayName,
            readAt: now.addingTimeInterval(-60)
        )
        var state = ProviderState(lastGood: snapshot, status: .live)
        if name == "dimmed" { state.lastGood = nil }
        return state
    }

    // MARK: - Interactive Probe

    @MainActor
    public static func runInteractiveProbe() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)

        let now = fixtureCapturedAt
        let (view, model) = makeThreeProvidersManyPoolsPopover(now: now, maxPopoverHeight: 600)

        model.setQuitAction {
            NSApp.terminate(nil)
        }

        let themedView = view
            .frame(width: 420)

        let hostingView = NSHostingView(rootView: themedView)
        let targetSize = hostingView.fittingSize
        let width = max(420, targetSize.width)
        let height = max(300, min(700, targetSize.height))

        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Quota Finch — offline interaction probe"
        window.contentView = hostingView
        window.isReleasedWhenClosed = false
        window.center()

        model.onAppearanceChanged = { [weak window] pref in
            window?.appearance = pref
        }
        if let currentApp = model.resolvedAppearance {
            window.appearance = currentApp
        }

        final class ProbeWindowDelegate: NSObject, NSWindowDelegate {
            func windowWillClose(_ notification: Notification) {
                NSApp.terminate(nil)
            }
        }
        let delegate = ProbeWindowDelegate()
        window.delegate = delegate

        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        app.run()
    }

    // MARK: - Settings Scenarios

    public struct SettingsScenario {
        public let filename: String
        public let view: AnyView

        public init(filename: String, view: AnyView) {
            self.filename = filename
            self.view = view
        }
    }

    public static func makeConfiguredSettingsScenarios() -> [SettingsScenario] {
        let now = Date(timeIntervalSince1970: fixedTimestamp)

        // 1. settings_general
        let (generalItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex, .antigravity])
        let generalScenario = SettingsScenario(
            filename: "settings_general",
            view: AnyView(GeneralSettingsPane(model: generalItem))
        )

        // 1a. settings_general_login_on
        let (generalOnItem, _, _) = makeHarness(
            now: now,
            pinned: [.claude, .codex, .antigravity],
            loginItem: LoginItemControl(status: { .enabled }, register: {}, unregister: {}, openSystemSettings: {})
        )
        let generalOnScenario = SettingsScenario(
            filename: "settings_general_login_on",
            view: AnyView(GeneralSettingsPane(model: generalOnItem))
        )

        // 1b. settings_general_login_off
        let (generalOffItem, _, _) = makeHarness(
            now: now,
            pinned: [.claude, .codex, .antigravity],
            loginItem: LoginItemControl(status: { .notRegistered }, register: {}, unregister: {}, openSystemSettings: {})
        )
        let generalOffScenario = SettingsScenario(
            filename: "settings_general_login_off",
            view: AnyView(GeneralSettingsPane(model: generalOffItem))
        )

        // 1c. settings_general_login_waiting_approval
        let (generalApprovalItem, _, _) = makeHarness(
            now: now,
            pinned: [.claude, .codex, .antigravity],
            loginItem: LoginItemControl(status: { .requiresApproval }, register: {}, unregister: {}, openSystemSettings: {})
        )
        let generalApprovalScenario = SettingsScenario(
            filename: "settings_general_login_waiting_approval",
            view: AnyView(GeneralSettingsPane(model: generalApprovalItem))
        )

        // 1d. settings_general_login_unknown
        let (generalUnknownItem, _, _) = makeHarness(
            now: now,
            pinned: [.claude, .codex, .antigravity],
            loginItem: LoginItemControl(status: { .unknown(7) }, register: {}, unregister: {}, openSystemSettings: {})
        )
        let generalUnknownScenario = SettingsScenario(
            filename: "settings_general_login_unknown",
            view: AnyView(GeneralSettingsPane(model: generalUnknownItem))
        )

        // 1d-2. The reset notification's section, allowed and refused (plan 2026-12-12-reset-notification.md, step 7).
        let (notifyAllowedItem, _, _) = makeHarness(
            now: now,
            pinned: [.claude, .codex, .antigravity],
            loginItem: LoginItemControl(status: { .enabled }, register: {}, unregister: {}, openSystemSettings: {})
        )
        notifyAllowedItem.setLimitNotificationPermissionForProbe(.allowed)
        let notifyAllowedScenario = SettingsScenario(
            filename: "settings_general_notifications_allowed",
            view: AnyView(GeneralSettingsPane(model: notifyAllowedItem))
        )
        let (notifyRefusedItem, _, _) = makeHarness(
            now: now,
            pinned: [.claude, .codex, .antigravity],
            loginItem: LoginItemControl(status: { .enabled }, register: {}, unregister: {}, openSystemSettings: {})
        )
        notifyRefusedItem.setLimitNotificationPermissionForProbe(.refused)
        let notifyRefusedScenario = SettingsScenario(
            filename: "settings_general_notifications_refused",
            view: AnyView(GeneralSettingsPane(model: notifyRefusedItem))
        )

        // 1e. settings_general_login_first_launch_error
        let (generalErrorItem, _, _) = makeHarness(
            now: now,
            pinned: [.claude, .codex, .antigravity],
            loginItem: LoginItemControl(status: { .notRegistered }, register: {}, unregister: {}, openSystemSettings: {}),
            loginItemFirstLaunchError: "TestDomain 1: denied"
        )
        let generalErrorScenario = SettingsScenario(
            filename: "settings_general_login_first_launch_error",
            view: AnyView(GeneralSettingsPane(model: generalErrorItem))
        )

        // 2. settings_claude (Desktop loaded, no pending switch)
        let (claudeItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex, .antigravity], claudeDescriptor: ClaudeDesktopUsageReader.defaultDescriptor)
        let claudeDesktopSnapshot = makeClaudeDesktopSnapshot(now: now)
        claudeItem.updateUI(states: [.claude: ProviderState(lastGood: claudeDesktopSnapshot, status: .live)])
        let claudeScenario = SettingsScenario(
            filename: "settings_claude",
            view: providersTab(claudeItem, selecting: .claude)
        )

        // 3. settings_claude_pending (Desktop loaded, switch to CLI pending, a setup result line)
        let (claudePendingItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex, .antigravity], claudeDescriptor: ClaudeDesktopUsageReader.defaultDescriptor)
        claudePendingItem.updateUI(states: [.claude: ProviderState(lastGood: claudeDesktopSnapshot, status: .live)])
        claudePendingItem.selectClaudeSource(.cli)
        claudePendingItem.setClaudeDesktopSetupResultTextForProbe("Claude Desktop helper ready")
        let claudePendingScenario = SettingsScenario(
            filename: "settings_claude_pending",
            view: providersTab(claudePendingItem, selecting: .claude)
        )

        // 3b. settings_claude_cloud_credit
        let (claudeCreditItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex, .antigravity], claudeDescriptor: ClaudeDesktopUsageReader.defaultDescriptor)
        let claudeCreditSnapshot = makeClaudeCloudCreditSnapshot(now: now, readAt: now, locked: false)
        claudeCreditItem.updateUI(states: [.claude: ProviderState(lastGood: claudeCreditSnapshot, status: .live)])
        let claudeCreditScenario = SettingsScenario(
            filename: "settings_claude_cloud_credit",
            view: providersTab(claudeCreditItem, selecting: .claude)
        )

        // 3b2. settings_claude_card_rows (the three-row Claude reading, Cloud credit switched off the card)
        let (_, claudeCardRowsItem) = makeClaudePurchasedCreditPopover(now: fixtureCapturedAt)
        claudeCardRowsItem.setCardRow(.cloudCredit, for: .claude, shown: false)
        let claudeCardRowsScenario = SettingsScenario(
            filename: "settings_claude_card_rows",
            view: providersTab(claudeCardRowsItem, selecting: .claude)
        )

        // 3c. settings_claude_free_resets
        let (claudeFreeResetsItem, _, _) = makeHarness(now: fixtureCapturedAt, pinned: [.claude, .codex, .antigravity], claudeDescriptor: ClaudeDesktopUsageReader.defaultDescriptor)
        let expiry = ISO8601DateFormatter().date(from: "2026-10-22T16:00:00Z")!
        let claudeFreeResetsSnapshot = makeClaudeFreeResetSnapshot(now: fixtureCapturedAt, readAt: fixtureCapturedAt, freeResets: .available(expiries: [expiry]))
        claudeFreeResetsItem.updateUI(states: [.claude: ProviderState(lastGood: claudeFreeResetsSnapshot, status: .live)])
        let claudeFreeResetsScenario = SettingsScenario(
            filename: "settings_claude_free_resets",
            view: providersTab(claudeFreeResetsItem, selecting: .claude)
        )

        // 3d. settings_claude_free_resets_unreadable
        let (claudeFreeResetsUnreadableItem, _, _) = makeHarness(now: fixtureCapturedAt, pinned: [.claude, .codex, .antigravity], claudeDescriptor: ClaudeDesktopUsageReader.defaultDescriptor)
        let claudeFreeResetsUnreadableSnapshot = makeClaudeFreeResetsUnreadableSnapshot()
        claudeFreeResetsUnreadableItem.updateUI(states: [.claude: ProviderState(lastGood: claudeFreeResetsUnreadableSnapshot, status: .live)])
        let claudeFreeResetsUnreadableScenario = SettingsScenario(
            filename: "settings_claude_free_resets_unreadable",
            view: providersTab(claudeFreeResetsUnreadableItem, selecting: .claude)
        )

        // 3e. settings_claude_purchased_credit
        let (claudePurchasedCreditItem, _, _) = makeHarness(now: fixtureCapturedAt, pinned: [.claude, .codex, .antigravity], claudeDescriptor: ClaudeDesktopUsageReader.defaultDescriptor)
        let baseSnapshotForPurchased = makeClaudeCloudCreditSnapshot(now: fixtureCapturedAt, readAt: fixtureCapturedAt, locked: false)
        let claudePurchasedCreditReading = ProviderReading(
            windows: baseSnapshotForPurchased.windows,
            pools: baseSnapshotForPurchased.pools,
            freeResets: .available(expiries: [expiry]),
            cloudCredit: baseSnapshotForPurchased.cloudCredit,
            monthlySpend: .on(usedMinorUnits: 847, limitMinorUnits: 3500, decimalPlaces: 2, currency: "AUD"),
            purchasedCredit: .balance(minorUnits: 5492, exponent: 2, currency: "AUD")
        )
        let claudePurchasedCreditSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: claudePurchasedCreditReading,
            source: baseSnapshotForPurchased.source,
            sourceDisplayName: baseSnapshotForPurchased.sourceDisplayName,
            readAt: fixtureCapturedAt
        )
        claudePurchasedCreditItem.updateUI(states: [.claude: ProviderState(lastGood: claudePurchasedCreditSnapshot, status: .live)])
        let claudePurchasedCreditScenario = SettingsScenario(
            filename: "settings_claude_purchased_credit",
            view: providersTab(claudePurchasedCreditItem, selecting: .claude)
        )

        // 3f. settings_claude_purchased_credit_skipped
        let (claudePurchasedCreditSkippedItem, _, _) = makeHarness(now: fixtureCapturedAt, pinned: [.claude, .codex, .antigravity], claudeDescriptor: ClaudeDesktopUsageReader.defaultDescriptor)
        let claudePurchasedCreditSkippedReading = ProviderReading(
            windows: baseSnapshotForPurchased.windows,
            pools: baseSnapshotForPurchased.pools,
            freeResets: .available(expiries: [expiry]),
            cloudCredit: baseSnapshotForPurchased.cloudCredit,
            monthlySpend: .off,
            purchasedCredit: .unreadable(ClaudeFreeResetsDecoder.skippedNoWindowDetail)
        )
        let claudePurchasedCreditSkippedSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: claudePurchasedCreditSkippedReading,
            source: baseSnapshotForPurchased.source,
            sourceDisplayName: baseSnapshotForPurchased.sourceDisplayName,
            readAt: fixtureCapturedAt
        )
        claudePurchasedCreditSkippedItem.updateUI(states: [.claude: ProviderState(lastGood: claudePurchasedCreditSkippedSnapshot, status: .live)])
        let claudePurchasedCreditSkippedScenario = SettingsScenario(
            filename: "settings_claude_purchased_credit_skipped",
            view: providersTab(claudePurchasedCreditSkippedItem, selecting: .claude)
        )

        // 4. settings_codex (live with an earlier problem)
        let (codexItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex, .antigravity])
        let codexWin = UsageWindow(
            id: try! WindowID(validating: "codex.session"),
            pool: try! QuotaPool(validating: "codex.default"),
            period: .session,
            displayLabel: "Session",
            used: try! Percentage(used: 35.0),
            resetsAt: now.addingTimeInterval(3600),
            length: 5 * 60 * 60
        )
        let codexSnapshot = ProviderSnapshot(
            provider: .codex,
            reading: ProviderReading(windows: [codexWin], pools: []),
            source: try! SourceID(validating: "codex.cli"),
            sourceDisplayName: "Codex CLI",
            readAt: now.addingTimeInterval(-180)
        )
        let codexFailure = ProviderFailureRecord(
            at: now.addingTimeInterval(-900),
            cause: .transport,
            detail: "connect: network unreachable"
        )
        codexItem.updateUI(states: [
            .codex: ProviderState(
                lastGood: codexSnapshot,
                status: .live,
                lastCompleted: now.addingTimeInterval(-180),
                lastFailure: codexFailure
            )
        ])
        let codexScenario = SettingsScenario(
            filename: "settings_codex",
            view: providersTab(codexItem, selecting: .codex)
        )

        // 4b. settings_codex_credits
        let (codexCreditsItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex, .antigravity])
        let codexCreditsSnapshot = makeCodexCreditsSnapshot(now: now, readAt: now)
        codexCreditsItem.updateUI(states: [
            .codex: ProviderState(
                lastGood: codexCreditsSnapshot,
                status: .live,
                lastCompleted: now
            )
        ])
        let codexCreditsScenario = SettingsScenario(
            filename: "settings_codex_credits",
            view: providersTab(codexCreditsItem, selecting: .codex)
        )

        // 4c. settings_codex_free_resets
        let (codexFreeResetsItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex, .antigravity])
        let codexFreeResetsSnapshot = makeCodexFreeResetsSnapshot(
            now: now,
            readAt: now,
            expiries: [
                Date(timeIntervalSince1970: 1794004382.770),
                Date(timeIntervalSince1970: 1794004382.770 + 13 * 86400)
            ]
        )
        codexFreeResetsItem.updateUI(states: [
            .codex: ProviderState(
                lastGood: codexFreeResetsSnapshot,
                status: .live,
                lastCompleted: now
            )
        ])
        let codexFreeResetsScenario = SettingsScenario(
            filename: "settings_codex_free_resets",
            view: providersTab(codexFreeResetsItem, selecting: .codex)
        )

        // 5. settings_antigravity (failing now, with a next check)
        let (agyItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex, .antigravity])
        let agyFailure = ProviderFailureRecord(
            at: now.addingTimeInterval(-15),
            cause: .transport,
            detail: "Antigravity process not responding"
        )
        agyItem.updateUI(states: [
            .antigravity: ProviderState(
                lastGood: nil,
                status: .failed("Antigravity process not responding"),
                nextAttemptAt: now.addingTimeInterval(420),
                lastAttempt: now.addingTimeInterval(-15),
                lastCompleted: now.addingTimeInterval(-15),
                lastFailure: agyFailure
            )
        ])
        let agyScenario = SettingsScenario(
            filename: "settings_antigravity",
            view: providersTab(agyItem, selecting: .antigravity)
        )

        // 6. settings_antigravity_failed_after_read (a good read 1m ago, then the withdrawal on failure)
        let (agyAfterReadItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex, .antigravity])
        agyAfterReadItem.updateUI(states: [.antigravity: antigravityFailedAfterReadState(now: now)])
        let agyAfterReadScenario = SettingsScenario(
            filename: "settings_antigravity_failed_after_read",
            view: providersTab(agyAfterReadItem, selecting: .antigravity)
        )

        // 6b. settings_antigravity_withdrawn_idle (the same withdrawal, then a cancelled refresh leaves it idle)
        let (agyWithdrawnIdleItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex, .antigravity])
        agyWithdrawnIdleItem.updateUI(states: [.antigravity: antigravityWithdrawnIdleState(now: now)])
        let agyWithdrawnIdleScenario = SettingsScenario(
            filename: "settings_antigravity_withdrawn_idle",
            view: providersTab(agyWithdrawnIdleItem, selecting: .antigravity)
        )

        // 7. settings_codex_off (the settings_codex state, then Codex off and selected)
        let (codexOffItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex, .antigravity])
        codexOffItem.updateUI(states: [
            .codex: ProviderState(lastGood: codexSnapshot, status: .live, lastCompleted: now.addingTimeInterval(-180), lastFailure: codexFailure)
        ])
        codexOffItem.setProvider(.codex, on: false)
        let codexOffScenario = SettingsScenario(
            filename: "settings_codex_off",
            view: providersTab(codexOffItem, selecting: .codex)
        )

        // 8. settings_reordered_antigravity_failed (Claude, Antigravity, Codex; Codex off; Antigravity failing)
        let (reorderedItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex, .antigravity])
        reorderedItem.updateUI(states: [.antigravity: antigravityFailedAfterReadState(now: now)])
        reorderedItem.moveProviders(fromOffsets: IndexSet(integer: 2), toOffset: 1)
        reorderedItem.setProvider(.codex, on: false)
        let reorderedScenario = SettingsScenario(
            filename: "settings_reordered_antigravity_failed",
            view: providersTab(reorderedItem, selecting: .antigravity)
        )

        return [
            generalScenario,
            generalOnScenario,
            generalOffScenario,
            generalApprovalScenario,
            generalUnknownScenario,
            notifyAllowedScenario,
            notifyRefusedScenario,
            generalErrorScenario,
            claudeScenario,
            claudeCreditScenario,
            claudeCardRowsScenario,
            claudeFreeResetsScenario,
            claudeFreeResetsUnreadableScenario,
            claudePurchasedCreditScenario,
            claudePurchasedCreditSkippedScenario,
            claudePendingScenario,
            codexScenario,
            codexCreditsScenario,
            codexFreeResetsScenario,
            agyScenario,
            agyAfterReadScenario,
            agyWithdrawnIdleScenario,
            codexOffScenario,
            reorderedScenario,
        ]
    }

    /// The Providers tab with one provider selected, as Settings shows it since v1.3 (4 Nov 2026).
    /// The offscreen render draws the selected row as a solid black bar, because `cacheDisplay` cannot draw the
    /// sidebar's selection material. A real window draws the usual grey highlight: captured on screen on 6 Nov 2026,
    /// `scratch/v1.3-settings-2026-11-04/slice1/real-window/`.
    private static func providersTab(_ model: CoordinatorStatusItem, selecting provider: ProviderID) -> AnyView {
        model.settingsSelectedProvider = provider
        return AnyView(ProvidersSettingsPane(model: model))
    }

    // MARK: - Popover Scenarios

    public struct PopoverScenario {
        public let filename: String
        public let view: SingleProviderPopoverView
        public let scrollToBottom: Bool
        public let appearanceOverride: NSAppearance?

        public init(
            filename: String,
            view: SingleProviderPopoverView,
            scrollToBottom: Bool = false,
            appearanceOverride: NSAppearance? = nil
        ) {
            self.filename = filename
            self.view = view
            self.scrollToBottom = scrollToBottom
            self.appearanceOverride = appearanceOverride
        }
    }

    // MARK: - Tokens Scenarios

    static let tokensHomeVariable = "QUOTA_FINCH_PROBE_TOKENS_HOME"

    /// The Tokens view (tokens view plan, Task 7). With `QUOTA_FINCH_PROBE_TOKENS_HOME` set, also reads the logs under
    /// that folder as its home, writes `popover_tokens_home.txt` in `reference-days.py`'s format for the gate's `diff`,
    /// and renders `popover_tokens_home`. That PNG shows real usage, so it is never committed.
    static func makeTokensPopoverScenarios(directory: URL) -> [PopoverScenario] {
        let now = fixtureCapturedAt
        let calendar = Calendar.current
        let reads = tokensFixture(now: now, calendar: calendar)
        func with(_ provider: ProviderID, failures: [TokenFailureKind], undated: Int = 0) -> TokenLogRead {
            guard case .read(let log)? = reads[provider] else { preconditionFailure("the fixture reads every log") }
            return .read(TokenLog(days: log.days, failures: failures.map { TokenFileFailure(file: "f", kind: $0, reason: "probe") },
                                  undatedTokens: undated))
        }
        let notes: [ProviderID: TokenLogRead] = [
            .claude: with(.claude, failures: [.unexpectedFormat]),
            .codex: with(.codex, failures: [.unexpectedFormat, .unreadable, .unexpectedFormat]),
            .antigravity: with(.antigravity, failures: [.changedWhileReading, .database], undated: 1_200_000),
        ]
        let codexHover = TokensHover(provider: .codex,
                                     start: calendar.date(byAdding: .day, value: -2, to: calendar.startOfDay(for: now))!)
        // Each scenario that is not a plain read shows one state per provider, so one render covers three states.
        let scenarios: [(name: String, state: TokensState, hover: TokensHover?)] = [
            ("popover_tokens", .loaded(reads, calendar: calendar), nil),
            ("popover_tokens_hover", .loaded(reads, calendar: calendar), codexHover),
            ("popover_tokens_loading", .loading, nil),
            ("popover_tokens_notes", .loaded(notes, calendar: calendar), nil),
            ("popover_tokens_no_logs", .loaded([.claude: reads[.claude]!, .codex: .noLogs, .antigravity: .noLogs],
                                               calendar: calendar), nil),
            ("popover_tokens_unreadable_folder", .loaded([.claude: .unreadable(errno: EACCES), .codex: .changedWhileReading,
                                                         .antigravity: .tooManyCalls(count: 123_000_000)], calendar: calendar), nil),
            ("popover_tokens_unwired", .unwired, nil),
        ]
        var result = scenarios.map { scenario in
            let (_, model) = makeThreeProvidersManyPoolsPopover(now: now)
            model.setTokensStateForProbe(scenario.state, hover: scenario.hover)
            return PopoverScenario(filename: "\(scenario.name).png", view: SingleProviderPopoverView(model: model))
        }
        if let home = ProcessInfo.processInfo.environment[tokensHomeVariable] {
            let realNow = Date()
            // The app's width rule, so a gate run with MallocLargeCache=0 checks the counts of the threaded read.
            let ledger = TokenLedger(home: URL(fileURLWithPath: home, isDirectory: true),
                                     fileWidth: TokenLedger.fileWidth(environment: ProcessInfo.processInfo.environment))
            let homeReads = readTokens(ledger, calendar: calendar)
            let fileURL = directory.appendingPathComponent("popover_tokens_home.txt")
            do {
                try Data(tokensReferenceText(homeReads, now: realNow, calendar: calendar).utf8).write(to: fileURL)
                print("wrote \(fileURL.path)")
            } catch {
                FileHandle.standardError.write(Data("probe: could not write popover_tokens_home.txt: \(error)\n".utf8))
            }
            let (_, model) = makeThreeProvidersManyPoolsPopover(now: realNow)
            model.setTokensStateForProbe(.loaded(homeReads, calendar: calendar))
            result.append(PopoverScenario(filename: "popover_tokens_home.png", view: SingleProviderPopoverView(model: model)))
        }
        return result
    }

    /// Thirty local days per log, ending on `now`'s day. The totals reach all five levels, as Mark's do (plan Task 7,
    /// "Levels"), and the Codex day two days back carries 100 tokens of no stated kind for the hover render.
    private static func tokensFixture(now: Date, calendar: Calendar) -> [ProviderID: TokenLogRead] {
        let today = calendar.startOfDay(for: now)
        func log(_ millions: [Double], unsplitOffset: Int? = nil, split: (Int) -> TokenCounts) -> TokenLogRead {
            precondition(millions.count == 30, "one value per day, oldest first")
            var days: [Date: TokenCounts] = [:]
            for (offset, value) in millions.reversed().enumerated() where value > 0 {
                var counts = split(Int(value * 1_000_000))
                if offset == unsplitOffset { counts.unsplit = 100 }
                days[calendar.date(byAdding: .day, value: -offset, to: today)!] = counts
            }
            return .read(TokenLog(days: days, failures: [], undatedTokens: 0))
        }
        // Rough shares of each tool's real split, so a hover reads like a real day.
        let claude = log([120, 85, 240, 618, 39, 52, 310, 180, 95, 410, 260, 75, 140, 330, 210,
                          66, 290, 505, 150, 88, 230, 175, 360, 120, 45, 270, 190, 420, 315, 64]) { total in
            TokenCounts(input: total / 300, cacheWrite: total / 20, cacheRead: total - total / 300 - total / 20 - total / 60,
                        output: total / 60)
        }
        let codex = log([12, 0, 8, 45, 3, 22, 98, 0, 15, 31, 7, 0, 54, 18, 9,
                         27, 0, 63, 11, 4, 36, 0, 19, 72, 25, 6, 41, 14, 0, 12.7], unsplitOffset: 2) { total in
            TokenCounts(input: total / 30, cacheRead: total - total / 30 - total / 24, output: total / 24)
        }
        let antigravity = log([0, 0, 0.1, 5, 0, 12, 0, 342, 40, 0, 0, 8, 150, 0, 22,
                               0, 0, 3, 60, 0, 0, 110, 0, 0, 18, 0, 7, 0, 95, 2]) { total in
            TokenCounts(input: total / 12, cacheRead: total - total / 12 - total / 30, output: total / 30)
        }
        return [.claude: claude, .codex: codex, .antigravity: antigravity]
    }

    /// The probe runs on the main thread with no run loop turning, so it waits for the ledger on a semaphore. The
    /// ledger is an actor on the cooperative pool and never needs the main thread, so the wait cannot deadlock.
    private static func readTokens(_ ledger: TokenLedger, calendar: Calendar) -> [ProviderID: TokenLogRead] {
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<[ProviderID: TokenLogRead]>(initialState: [:])
        Task.detached {
            let reads = await ledger.read(calendar: calendar)
            result.withLock { $0 = reads }
            done.signal()
        }
        done.wait()
        return result.withLock { $0 }
    }

    /// The lines `reference-days.py` prints, character for character, so the gate compares the app with the oracle
    /// by `diff` (plan, "Reference and gate").
    static func tokensReferenceText(_ reads: [ProviderID: TokenLogRead], now: Date, calendar: Calendar) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = calendar.timeZone
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let grouping = NumberFormatter()
        grouping.locale = Locale(identifier: "en_GB")
        grouping.numberStyle = .decimal
        func grouped(_ value: Int) -> String { grouping.string(from: NSNumber(value: value))! }
        let span = TokenDays.days([:], now: now, calendar: calendar)
        var lines = ["Local days \(dateFormatter.string(from: span.first!.start)) to \(dateFormatter.string(from: span.last!.start)). "
                     + "Columns: total, then input, cacheWrite, cacheRead, output, unsplit."]
        for provider in [ProviderID.claude, .codex, .antigravity] {
            lines.append(TokensPresentation.logName(provider)!)
            switch reads[provider]! {
            case .noLogs:
                lines.append("  no logs")
            case .unreadable(let errno):
                lines.append("  unreadable errno \(errno)")
            case .tooManyCalls(let count):
                lines.append("  too many calls \(grouped(count))")
            case .changedWhileReading:
                lines.append("  changed while reading")
            case .read(let log):
                let days = TokenDays.days(log.days, now: now, calendar: calendar)
                for day in days {
                    let c = day.counts
                    let total = grouped(c.total)
                    lines.append("  \(dateFormatter.string(from: day.start)) \(String(repeating: " ", count: max(0, 15 - total.count)))\(total)  "
                                 + [c.input, c.cacheWrite, c.cacheRead, c.output, c.unsplit].map(grouped).joined(separator: "  "))
                }
                lines.append("  7 days \(grouped(TokenDays.total(days, last: 7))); 30 days \(grouped(TokenDays.total(days, last: 30)))")
                let failed = TokenFailureKind.allCases.compactMap { kind -> String? in
                    let count = log.failures.filter { $0.kind == kind }.count
                    return count == 0 ? nil : "\(kind.rawValue) \(count)"
                }
                lines.append("  failed files: " + (failed.isEmpty ? "none" : failed.joined(separator: ", ")))
                lines.append("  undated tokens (all time): \(grouped(log.undatedTokens))")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static let historyPopoverScenarioCache = buildHistoryPopoverScenarios()

    static func makeHistoryPopoverScenarios() -> [PopoverScenario] {
        historyPopoverScenarioCache
    }

    public static func makeConfiguredPopoverScenarios() -> [PopoverScenario] {
        let now = Date(timeIntervalSince1970: fixedTimestamp)

        // 1. Two providers where one has two pools
        let (viewTwoPools, _) = makeTwoPoolsPopover(now: now)

        // 2. Provider with no live snapshot (unavailable)
        let (viewNoLiveSnapshot, _) = makeNoLiveSnapshotPopover(now: now)

        // 3. Rate-limited provider
        let (viewRateLimited, _) = makeRateLimitedPopover(now: now)

        // 4. Provider whose reading has expired
        let (viewExpired, _) = makeReadingExpiredPopover(now: now)

        // 5. Provider with live snapshot but lapsed session window
        let (viewLapsed, _) = makeLapsedSessionPopover(now: now)

        // 6. Provider with idle rolling window
        let (viewIdleRolling, _) = makeIdleRollingPopover(now: now)

        // 7. Authorise Access button
        let (viewAuthoriseAccess, _) = makeAuthoriseAccessPopover(now: now)

        // 8. Legacy .unknown semantics omitting reset line
        let (viewLegacyUnknown, _) = makeLegacyUnknownPopover(now: now)

        // 9. Diagnostic failure with stale lastGood (factual header age + no current reading footer)
        let (viewStaleDiagnostic, _) = makeStaleDiagnosticPopover(now: now)
        let (viewAntigravityFailedAfterRead, _) = makeAntigravityFailedAfterReadPopover(now: now)
        let (viewAntigravityWithdrawnIdle, _) = makeAntigravityFailedAfterReadPopover(now: now, antigravity: antigravityWithdrawnIdleState(now: now))

        // 10. Claude helper missing
        let (viewClaudeHelperMissing, _) = makeClaudeHelperMissingPopover(now: now)

        // 11. Claude helper spawn failed
        let (viewClaudeHelperSpawnFailed, _) = makeClaudeHelperSpawnFailedPopover(now: now)

        // 12. Claude credential unreadable
        let (viewClaudeCredentialUnreadable, _) = makeClaudeCredentialUnreadablePopover(now: now)

        // 13. Claude access denied
        let (viewClaudeAccessDenied, _) = makeClaudeAccessDeniedPopover(now: now)

        // 13b. Claude behind a Cloudflare challenge: the card's sentence (12 Nov 2026)
        let (viewClaudeCloudflareChallenge, _) = makeClaudeCloudflareChallengePopover(now: now)

        // 14. Codex with multiple pools from live capture fixture (capture clock: 2026-09-06T13:00:04.631Z)
        let (viewCodexMultiplePools, _) = makeCodexMultipleLimitsPopover(now: fixtureCapturedAt)
        let (viewCodexCredits, _) = makeCodexCreditsPopover(now: fixtureCapturedAt)
        let (viewCodexCreditsFailed, _) = makeCodexCreditsFailedPopover(now: fixtureCapturedAt)
        let (viewCodexFreeResets, _) = makeCodexFreeResetsPopover(now: fixtureCapturedAt)
        let (viewClaudeCloudCredit, _) = makeClaudeCloudCreditPopover(now: fixtureCapturedAt, locked: false)
        let (viewClaudeCloudCreditLocked, _) = makeClaudeCloudCreditPopover(now: fixtureCapturedAt, locked: true)
        let (viewClaudeFreeReset, _) = makeClaudeFreeResetPopover(now: fixtureCapturedAt)
        let (viewClaudePurchasedCredit, _) = makeClaudePurchasedCreditPopover(now: fixtureCapturedAt)
        // Mark's card from 18 Oct 2026: a free reset, a spent cloud credit and usage credits.
        let (viewClaudeCloudCreditSpent, _) = makeClaudePurchasedCreditPopover(now: fixtureCapturedAt, cloudCreditRemaining: 0)
        // The same card with Cloud credit switched off: the rows close up, and Settings still lists it (12 Nov 2026).
        let (viewClaudeCloudCreditHidden, claudeCloudCreditHiddenItem) = makeClaudePurchasedCreditPopover(now: fixtureCapturedAt)
        claudeCloudCreditHiddenItem.setCardRow(.cloudCredit, for: .claude, shown: false)

        // 15. Tall popover with three providers and many pools (capture clock: 2026-09-06T13:00:04.631Z)
        let (viewThreeProvidersManyPools, _) = makeThreeProvidersManyPoolsPopover(now: fixtureCapturedAt)

        // 16. Tall popover scrolled to top (top light/dark PNGs)
        let (viewThreeProvidersTop, _) = makeThreeProvidersManyPoolsPopover(now: fixtureCapturedAt)

        // 17. Tall popover scrolled to bottom reaching Spark weekly row (bottom light/dark PNGs)
        let (viewThreeProvidersBottom, _) = makeThreeProvidersManyPoolsPopover(now: fixtureCapturedAt)

        // 17b. The README and portfolio image: three providers, every reading healthy, made-up numbers.
        let (viewShowcase, _) = makeShowcasePopover(now: fixtureCapturedAt)

        // 18. Resetting core cell (Gemini 5h past reset, week eligible)
        let (viewResetting, _) = makeResettingPopover(now: now)

        // 19. Resetting core cell for weekly-only provider (Codex weekly past reset)
        let (viewResettingWeek, _) = makeResettingWeekPopover(now: now)

        // 20. Resetting status block for side-only provider (Antigravity 3p session past reset, no Gemini)
        let (viewResettingSideOnly, _) = makeResettingSideOnlyPopover(now: now)

        // 21. Claude with Fable weekly side pool
        let (viewClaudeFable, _) = makeClaudeFablePopover(now: now)

        // 22. Antigravity alone with the Gemini 4 Argon group: the 16 Oct 2026 capture's values (folded, then expanded
        // with Details), and one scenario with invented used values to draw Argon as a fixed-boundary window
        let (viewAntigravityArgonFolded, _) = makeAntigravityArgonPopover(
            now: now, gemini5hUsed: 0, geminiWeeklyUsed: 8.57208, threeP5hUsed: 0, threePWeeklyUsed: 0,
            argonWeeklyUsed: 0, expandedPools: [], expandsDetails: false
        )
        let (viewAntigravityArgonIdle, _) = makeAntigravityArgonPopover(
            now: now, gemini5hUsed: 0, geminiWeeklyUsed: 8.57208, threeP5hUsed: 0, threePWeeklyUsed: 0,
            argonWeeklyUsed: 0, expandedPools: ["3p", "gemini-argon-wtu"], expandsDetails: true
        )
        // The idle scenario's Details rows sit below the 600-point popover, so a second copy is drawn scrolled to the
        // bottom. Without it no render showed Argon's idle Details rows (Codex code review, 16 Oct 2026).
        let (viewAntigravityArgonIdleDetails, _) = makeAntigravityArgonPopover(
            now: now, gemini5hUsed: 0, geminiWeeklyUsed: 8.57208, threeP5hUsed: 0, threePWeeklyUsed: 0,
            argonWeeklyUsed: 0, expandedPools: ["3p", "gemini-argon-wtu"], expandsDetails: true
        )
        let (viewAntigravityArgonUsed, _) = makeAntigravityArgonPopover(
            now: now, gemini5hUsed: 20, geminiWeeklyUsed: 30, threeP5hUsed: 10, threePWeeklyUsed: 40,
            argonWeeklyUsed: 62, expandedPools: ["3p", "gemini-argon-wtu"], expandsDetails: false
        )
        // 23. The payload idle rule: a chained window beside rolling ones (history read of 2026-10-11T22:51:44Z), drawn
        // twice so the Details rows below the fold are seen, and every window unused, as read live on 16 Oct 2026.
        let (viewAntigravityChainedBesideRolling, _) = makeAntigravityChainedBesideRollingPopover(now: now)
        let (viewAntigravityChainedBesideRollingDetails, _) = makeAntigravityChainedBesideRollingPopover(now: now)
        let (viewAntigravityAllUnused, _) = makeAntigravityArgonPopover(
            now: now, gemini5hUsed: 0, geminiWeeklyUsed: 0, threeP5hUsed: 0, threePWeeklyUsed: 0,
            argonWeeklyUsed: 0, expandedPools: [], expandsDetails: false
        )

        // 24. The 25 Nov 2026 capture: both "Claude and GPT models" limits untouched, with no reset. Drawn with the 3p
        // pool expanded, then again scrolled to the bottom so the Details rows are seen.
        let (viewAntigravityUntouched3p, _) = makeAntigravityUntouched3pPopover(now: now, expandsDetails: false)
        let (viewAntigravityUntouched3pDetails, _) = makeAntigravityUntouched3pPopover(now: now, expandsDetails: true)
        // 25. Plans with weekly limits only. The free plan (Gemini weekly alone): used and untouched, each folded and with
        // Details, and unused with a reset the decoder cannot read as rolling. The two-group shape, reported for
        // Google AI Plus: a weekly limit for each group.
        let (viewAntigravityFree, _) = makeAntigravityWeeklyOnlyPopover(now: now, includes3p: false, expandsDetails: false)
        let (viewAntigravityFreeDetails, _) = makeAntigravityWeeklyOnlyPopover(now: now, includes3p: false, expandsDetails: true)
        let (viewAntigravityFreeUntouched, _) = makeAntigravityWeeklyOnlyPopover(now: now, includes3p: false, expandsDetails: false, gemini: .untouched)
        let (viewAntigravityFreeUntouchedDetails, _) = makeAntigravityWeeklyOnlyPopover(now: now, includes3p: false, expandsDetails: true, gemini: .untouched)
        let (viewAntigravityFreeUnknownReset, _) = makeAntigravityWeeklyOnlyPopover(now: now, includes3p: false, expandsDetails: true, gemini: .unusedWithReset)
        let (viewAntigravityBothWeekly, _) = makeAntigravityWeeklyOnlyPopover(now: now, includes3p: true, expandsDetails: true)
        // 26. A limit Antigravity marks as disabled shows words and no number: Gemini's 5h limit behind a used-up week, the
        // same in the side pool, and a week marked with no cause.
        let (viewAntigravity5hBlocked, _) = makeAntigravityWithheldPopover(now: now, limit: .gemini5hBlocked)
        let (viewAntigravity3p5hBlocked, _) = makeAntigravityWithheldPopover(now: now, limit: .threeP5hBlocked)
        let (viewAntigravityWeeklyUnavailable, _) = makeAntigravityWithheldPopover(now: now, limit: .geminiWeeklyUnavailable)
        // Pace tick plan (2026-12-14), T7.
        let (viewCodexUnusedSession, _) = makeCodexUnusedSessionPopover(expandsDetails: false)
        let (viewCodexUnusedSessionDetails, _) = makeCodexUnusedSessionPopover(expandsDetails: true)
        let (viewPaceTickEnds, _) = makePaceTickEndsPopover()
        let (viewPaceTickOverWarningFills, _) = makePaceTickOverWarningFillsPopover()
        let (viewShowcaseHighContrast, _) = makeShowcasePopover()

        return [
            PopoverScenario(filename: "popover_two_pools.png", view: viewTwoPools),
            PopoverScenario(filename: "popover_no_live_snapshot.png", view: viewNoLiveSnapshot),
            PopoverScenario(filename: "popover_rate_limited.png", view: viewRateLimited),
            PopoverScenario(filename: "popover_reading_expired.png", view: viewExpired),
            PopoverScenario(filename: "popover_lapsed_session.png", view: viewLapsed),
            PopoverScenario(filename: "popover_idle_rolling.png", view: viewIdleRolling),
            PopoverScenario(filename: "popover_authorise_access.png", view: viewAuthoriseAccess),
            PopoverScenario(filename: "popover_legacy_unknown.png", view: viewLegacyUnknown),
            PopoverScenario(filename: "popover_stale_diagnostic.png", view: viewStaleDiagnostic),
            PopoverScenario(filename: "popover_antigravity_failed_after_read.png", view: viewAntigravityFailedAfterRead),
            PopoverScenario(filename: "popover_antigravity_withdrawn_idle.png", view: viewAntigravityWithdrawnIdle),
            PopoverScenario(filename: "popover_claude_helper_missing.png", view: viewClaudeHelperMissing),
            PopoverScenario(filename: "popover_claude_helper_spawn_failed.png", view: viewClaudeHelperSpawnFailed),
            PopoverScenario(filename: "popover_claude_credential_unreadable.png", view: viewClaudeCredentialUnreadable),
            PopoverScenario(filename: "popover_claude_access_denied.png", view: viewClaudeAccessDenied),
            PopoverScenario(filename: "popover_claude_cloudflare_challenge.png", view: viewClaudeCloudflareChallenge),
            PopoverScenario(filename: "popover_codex_multiple_pools.png", view: viewCodexMultiplePools),
            PopoverScenario(filename: "popover_codex_credits.png", view: viewCodexCredits),
            PopoverScenario(filename: "popover_codex_credits_failed.png", view: viewCodexCreditsFailed),
            PopoverScenario(filename: "popover_codex_free_reset.png", view: viewCodexFreeResets),
            PopoverScenario(filename: "popover_claude_cloud_credit.png", view: viewClaudeCloudCredit),
            PopoverScenario(filename: "popover_claude_cloud_credit_locked.png", view: viewClaudeCloudCreditLocked),
            PopoverScenario(filename: "popover_claude_free_reset.png", view: viewClaudeFreeReset),
            PopoverScenario(filename: "popover_claude_purchased_credit.png", view: viewClaudePurchasedCredit),
            PopoverScenario(filename: "popover_claude_cloud_credit_spent.png", view: viewClaudeCloudCreditSpent),
            PopoverScenario(filename: "popover_claude_cloud_credit_hidden.png", view: viewClaudeCloudCreditHidden),
            PopoverScenario(filename: "popover_three_providers_many_pools.png", view: viewThreeProvidersManyPools),
            PopoverScenario(filename: "popover_three_providers_many_pools_top.png", view: viewThreeProvidersTop, scrollToBottom: false),
            PopoverScenario(filename: "popover_three_providers_many_pools_bottom.png", view: viewThreeProvidersBottom, scrollToBottom: true),
            PopoverScenario(filename: "popover_showcase.png", view: viewShowcase),
            PopoverScenario(filename: "popover_resetting.png", view: viewResetting),
            PopoverScenario(filename: "popover_resetting_week.png", view: viewResettingWeek),
            PopoverScenario(filename: "popover_resetting_side_only.png", view: viewResettingSideOnly),
            PopoverScenario(filename: "popover_claude_fable.png", view: viewClaudeFable),
            PopoverScenario(filename: "popover_antigravity_argon_folded.png", view: viewAntigravityArgonFolded),
            PopoverScenario(filename: "popover_antigravity_argon_idle.png", view: viewAntigravityArgonIdle),
            PopoverScenario(filename: "popover_antigravity_argon_idle_details.png", view: viewAntigravityArgonIdleDetails, scrollToBottom: true),
            PopoverScenario(filename: "popover_antigravity_argon_used.png", view: viewAntigravityArgonUsed),
            PopoverScenario(filename: "popover_antigravity_chained_beside_rolling.png", view: viewAntigravityChainedBesideRolling),
            PopoverScenario(filename: "popover_antigravity_chained_beside_rolling_details.png", view: viewAntigravityChainedBesideRollingDetails, scrollToBottom: true),
            PopoverScenario(filename: "popover_antigravity_all_unused.png", view: viewAntigravityAllUnused),
            PopoverScenario(filename: "popover_antigravity_untouched_3p.png", view: viewAntigravityUntouched3p),
            PopoverScenario(filename: "popover_antigravity_untouched_3p_details.png", view: viewAntigravityUntouched3pDetails, scrollToBottom: true),
            PopoverScenario(filename: "popover_antigravity_free.png", view: viewAntigravityFree),
            PopoverScenario(filename: "popover_antigravity_free_details.png", view: viewAntigravityFreeDetails),
            PopoverScenario(filename: "popover_antigravity_free_untouched.png", view: viewAntigravityFreeUntouched),
            PopoverScenario(filename: "popover_antigravity_free_untouched_details.png", view: viewAntigravityFreeUntouchedDetails),
            PopoverScenario(filename: "popover_antigravity_free_unknown_reset.png", view: viewAntigravityFreeUnknownReset),
            PopoverScenario(filename: "popover_antigravity_both_weekly.png", view: viewAntigravityBothWeekly),
            PopoverScenario(filename: "popover_antigravity_5h_blocked.png", view: viewAntigravity5hBlocked),
            PopoverScenario(filename: "popover_antigravity_3p_5h_blocked.png", view: viewAntigravity3p5hBlocked),
            PopoverScenario(filename: "popover_antigravity_weekly_unavailable.png", view: viewAntigravityWeeklyUnavailable),
            PopoverScenario(filename: "popover_codex_unused_session.png", view: viewCodexUnusedSession),
            PopoverScenario(filename: "popover_codex_unused_session_details.png", view: viewCodexUnusedSessionDetails, scrollToBottom: true),
            PopoverScenario(filename: "popover_pace_tick_ends.png", view: viewPaceTickEnds),
            PopoverScenario(filename: "popover_pace_tick_over_warning_fills.png", view: viewPaceTickOverWarningFills),
            // The probe applies an override to both its passes, so each writes two identical files. It does not set
            // SwiftUI's colorSchemeContrast, so these check AppKit's colours only (Neon, plan review B7).
            PopoverScenario(filename: "popover_showcase_high_contrast_light.png", view: viewShowcaseHighContrast,
                            appearanceOverride: NSAppearance(named: .accessibilityHighContrastAqua)),
            PopoverScenario(filename: "popover_showcase_high_contrast_dark.png", view: viewShowcaseHighContrast,
                            appearanceOverride: NSAppearance(named: .accessibilityHighContrastDarkAqua))
        ] + makeFieldNotesCheckpointScenarios()
    }

    private static func makeFieldNotesCheckpointScenarios() -> [PopoverScenario] {
        let now = fixtureCapturedAt
        let keys = [
            "everyday", "zero_one", "hidden_exhaustion", "low_and_exhausted", "refreshing_values", "refreshing_empty",
            "retained_failure", "partial_expiry", "unsupported", "long_remedy", "header_gear",
            "appearance_light", "appearance_dark", "details_open", "all_off"
        ]
        return keys.map { key in
            let (_, model) = makeThreeProvidersManyPoolsPopover(now: now)
            for (provider, pools) in model.expandedPools {
                for pool in pools { model.togglePoolExpanded(provider: provider, pool: pool) }
            }
            var states = model.currentStates
            var appearanceOverride: NSAppearance? = nil
            switch key {
            case "everyday":
                states[.claude] = ProviderState(lastGood: makeClaudeSnapshotWithLapsedSession(now: now, weeklyUsed: 0), status: .live)
            case "zero_one":
                states[.claude] = ProviderState(lastGood: makeClaudeSnapshot(now: now, sessionUsed: 0, weeklyUsed: 1), status: .live)
            case "hidden_exhaustion":
                states[.antigravity] = ProviderState(lastGood: makeAntigravitySnapshot(now: now, gemini5hUsed: 20, threeP5hUsed: 100, threePWeeklyUsed: 100), status: .live)
            case "low_and_exhausted":
                states[.claude] = ProviderState(lastGood: makeClaudeSnapshot(now: now, sessionUsed: 90, weeklyUsed: 100), status: .live)
                states[.antigravity] = ProviderState(lastGood: makeAntigravitySnapshot(now: now, gemini5hUsed: 70, geminiWeeklyUsed: 30, threeP5hUsed: 70, threePWeeklyUsed: 10), status: .live)
            case "refreshing_values":
                states[.claude] = ProviderState(lastGood: states[.claude]?.lastGood, status: .refreshing)
            case "refreshing_empty":
                states[.claude] = ProviderState(status: .refreshing)
            case "retained_failure":
                states[.claude] = ProviderState(lastGood: states[.claude]?.lastGood, status: .authenticationRequired(remedy: "Sign in with Claude Code"))
            case "partial_expiry":
                let snapshot = states[.claude]!.lastGood!
                let windows = snapshot.windows.map { window in
                    // Claude's windows are always dated. An untouched one has no reset to move, so it stays.
                    guard let reset = window.resetsAt else { return window }
                    return UsageWindow(id: window.id, pool: window.pool, period: window.period, displayLabel: window.displayLabel,
                                       used: window.used, resetsAt: window.period == .session ? now : reset, semantics: window.semantics,
                                       length: window.length)
                }
                states[.claude] = ProviderState(lastGood: ProviderSnapshot(provider: .claude,
                    reading: ProviderReading(windows: windows, pools: snapshot.pools), source: snapshot.source,
                    sourceDisplayName: snapshot.sourceDisplayName, readAt: snapshot.readAt), status: .live)
            case "unsupported":
                states[.codex] = ProviderState(lastGood: states[.codex]?.lastGood, status: .failed("Unsupported window duration in base rate_limit"))
            case "long_remedy":
                states[.claude] = ProviderState(lastGood: states[.claude]?.lastGood,
                    status: .failed("The usage endpoint could not be reached. Check your connection, allow the network to become available, and refresh to retry the existing read. This diagnostic must remain fully readable without covering the footer controls."))
            case "header_gear", "footer_gear":
                states[.claude] = ProviderState(lastGood: makeClaudeSnapshot(now: now, sessionUsed: 20, weeklyUsed: 15), status: .live)
                model.selectClaudeSource(.desktop)
            case "appearance_light":
                model.selectAppearance(.light)
                appearanceOverride = model.resolvedAppearance
            case "appearance_dark":
                model.selectAppearance(.dark)
                appearanceOverride = model.resolvedAppearance
            case "all_off":
                for provider in model.orderedProviderIDs() { model.setProvider(provider, on: false) }
            case "details_open":
                states[.claude] = ProviderState(lastGood: makeClaudeSnapshotWithLapsedSession(now: now, weeklyUsed: 0), status: .live)
                model.toggleResetTimesExpanded(provider: .claude)
            default: break
            }
            model.updateUI(states: states)
            return PopoverScenario(
                filename: "field_notes_\(key).png",
                view: SingleProviderPopoverView(model: model, maxPopoverHeight: 600),
                appearanceOverride: appearanceOverride
            )
        }
    }

    private static func buildHistoryPopoverScenarios() -> [PopoverScenario] {
        let now = fixtureCapturedAt
        let historyScenarios: [(filename: String, span: HistorySpan, scrollToBottom: Bool)] = [
            (filename: "popover_history_24h", span: .day, scrollToBottom: false),
            (filename: "popover_history_7d", span: .week, scrollToBottom: false),
            (filename: "popover_history_30d", span: .month, scrollToBottom: false),
            (filename: "popover_history_30d_all_lines", span: .month, scrollToBottom: false),
            (filename: "popover_history_recording_since", span: .month, scrollToBottom: false),
            (filename: "popover_history_empty_provider", span: .day, scrollToBottom: false),
            (filename: "popover_history_five_providers_top", span: .day, scrollToBottom: false),
            (filename: "popover_history_five_providers_bottom", span: .day, scrollToBottom: true),
            (filename: "popover_history_equal_times", span: .day, scrollToBottom: false),
            (filename: "popover_history_unknown_provider", span: .day, scrollToBottom: false),
            (filename: "popover_history_no_history", span: .day, scrollToBottom: false),
            (filename: "popover_history_unreadable", span: .day, scrollToBottom: false),
            (filename: "popover_history_partial", span: .day, scrollToBottom: false),
            (filename: "popover_history_loading", span: .day, scrollToBottom: false),
            (filename: "popover_history_off_stretch", span: .day, scrollToBottom: false),
            (filename: "popover_history_off_whole_span", span: .day, scrollToBottom: false),
            (filename: "popover_history_off_session_only_7d", span: .week, scrollToBottom: false),
            (filename: "popover_history_off_partial_no_samples", span: .day, scrollToBottom: false),
            (filename: "popover_history_switch_not_recorded", span: .day, scrollToBottom: false)
        ]

        return historyScenarios.map { scenario in
            let (view, _) = makeHistoryPopover(now: now, span: scenario.span, scenario: scenario.filename)
            return PopoverScenario(
                filename: "\(scenario.filename).png",
                view: view,
                scrollToBottom: scenario.scrollToBottom
            )
        }
    }

    public static func makePopoverScenarios() -> [(String, SingleProviderPopoverView)] {
        makeConfiguredPopoverScenarios().map { ($0.filename, $0.view) }
    }

    // MARK: - History Window Scenarios

    public struct HistoryWindowScenario {
        public let filename: String
        public let fixture: String
        public let span: HistorySpan
        public let size: CGSize
        public let view: AnyView
        public let statusItem: CoordinatorStatusItem?
        public let appearanceOverride: NSAppearance?

        public init(
            filename: String,
            fixture: String,
            span: HistorySpan,
            size: CGSize = CGSize(width: 760, height: 500),
            view: AnyView,
            statusItem: CoordinatorStatusItem? = nil,
            appearanceOverride: NSAppearance? = nil
        ) {
            self.filename = filename
            self.fixture = fixture
            self.span = span
            self.size = size
            self.view = view
            self.statusItem = statusItem
            self.appearanceOverride = appearanceOverride
        }

        public init(
            filename: String,
            view: AnyView,
            appearanceOverride: NSAppearance? = nil,
            size: CGSize = CGSize(width: 760, height: 500)
        ) {
            self.filename = filename
            self.fixture = filename
            self.span = .day
            self.size = size
            self.view = view
            self.statusItem = nil
            self.appearanceOverride = appearanceOverride
        }
    }

    public static func buildHistoryWindowScenarios() -> [HistoryWindowScenario] {
        let now = fixtureCapturedAt
        var historyScenarios: [(filename: String, fixture: String, span: HistorySpan, size: CGSize)] = [
            (filename: "history_window_24h", fixture: "history_window_24h", span: .day, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_hover", fixture: "history_window_hover", span: .day, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_7d", fixture: "history_window_7d", span: .week, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_reset", fixture: "history_window_reset", span: .day, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_session_only_7d", fixture: "history_window_session_only_7d", span: .week, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_30d", fixture: "history_window_30d", span: .month, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_five_providers", fixture: "history_window_five_providers", span: .day, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_unknown_provider", fixture: "history_window_unknown_provider", span: .day, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_no_history", fixture: "history_window_no_history", span: .day, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_partial", fixture: "history_window_partial", span: .day, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_recording_since", fixture: "history_window_recording_since", span: .month, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_worst_case", fixture: "history_window_worst_case", span: .month, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_30d_tall", fixture: "history_window_30d_tall", span: .month, size: CGSize(width: 760, height: 800)),
            (filename: "history_window_30d_wide", fixture: "history_window_30d_wide", span: .month, size: CGSize(width: 1100, height: 500)),
            (filename: "history_window_30d_large", fixture: "history_window_30d_large", span: .month, size: CGSize(width: 1100, height: 800)),
            (filename: "history_window_off_stretch", fixture: "history_window_off_stretch", span: .week, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_off_hover", fixture: "history_window_off_hover", span: .day, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_days", fixture: "history_window_days", span: .month, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_days_hover", fixture: "history_window_days_hover", span: .month, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_days_hover_doubt", fixture: "history_window_days_hover_doubt", span: .month, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_days_hover_start", fixture: "history_window_days_hover_start", span: .month, size: CGSize(width: 760, height: 500)),
            (filename: "history_window_days_session_only", fixture: "history_window_days_session_only", span: .month, size: CGSize(width: 760, height: 500))
        ]
        // Real history, read-only, only when asked for: render it from a copy, and never commit the PNGs (Task 4 Step 6).
        if ProcessInfo.processInfo.environment[daysRealHistoryVariable] != nil {
            for provider in ["claude", "codex", "antigravity"] {
                let name = "history_window_days_real_\(provider)"
                historyScenarios.append((filename: name, fixture: name, span: .month, size: CGSize(width: 760, height: 500)))
            }
        }

        let seriesFixtures: [(fixture: String, span: HistorySpan)] = [
            ("history_window_unknown_provider", .day),
            ("history_window_worst_case", .month),
            ("history_window_30d", .month)
        ]
        let seriesHeights = stride(from: 320, through: 440, by: 20)
        for sf in seriesFixtures {
            for h in seriesHeights {
                historyScenarios.append((
                    filename: "\(sf.fixture)_w640_h\(h)",
                    fixture: sf.fixture,
                    span: sf.span,
                    size: CGSize(width: 640, height: CGFloat(h))
                ))
            }
        }

        return historyScenarios.map { scenario in
            let (view, statusItem) = makeHistoryWindow(now: now, span: scenario.span, scenario: scenario.fixture)
            return HistoryWindowScenario(
                filename: "\(scenario.filename).png",
                fixture: scenario.fixture,
                span: scenario.span,
                size: scenario.size,
                view: view,
                statusItem: statusItem
            )
        }
    }

    // MARK: - Embedded Codex Fixture
    public static let fixtureCapturedAt: Date = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: "2026-09-06T13:00:04.631Z") ?? Date(timeIntervalSince1970: 1788699604.631)
    }()

    public static let codexMultipleLimitsFixtureJSON = """
    {
      "additional_rate_limits" : [
        {
          "limit_name" : "GPT-5.3-Codex-Spark",
          "metered_feature" : "codex_bengalfox",
          "rate_limit" : {
            "allowed" : true,
            "limit_reached" : false,
            "primary_window" : {
              "limit_window_seconds" : 18000,
              "reset_after_seconds" : 18000,
              "reset_at" : 1788717604,
              "used_percent" : 0
            },
            "secondary_window" : {
              "limit_window_seconds" : 604800,
              "reset_after_seconds" : 588786,
              "reset_at" : 1789288390,
              "used_percent" : 0
            }
          }
        },
        {
          "limit_name" : "gpt-reserve",
          "metered_feature" : "base_model_inference",
          "rate_limit" : {
            "allowed" : true,
            "limit_reached" : false,
            "primary_window" : {
              "limit_window_seconds" : 604800,
              "reset_after_seconds" : 588786,
              "reset_at" : 1789288390,
              "used_percent" : 0
            },
            "secondary_window" : null
          }
        }
      ],
      "code_review_rate_limit" : null,
      "rate_limit" : {
        "allowed" : true,
        "limit_reached" : false,
        "primary_window" : {
          "limit_window_seconds" : 604800,
          "reset_after_seconds" : 588794,
          "reset_at" : 1789288398,
          "used_percent" : 43
        },
        "secondary_window" : null
      }
    }
    """

    public static func makeCodexMultipleLimitsSnapshot(
        now: Date,
        readAt: Date? = nil
    ) -> ProviderSnapshot {
        let reading = try! CodexUsageDecoder.decode(
            Data(codexMultipleLimitsFixtureJSON.utf8),
            expectedAccountScope: CredentialFingerprint(of: SecretString("acc_synthetic_test_account_0001"))
        )
        return ProviderSnapshot(
            provider: .codex,
            reading: reading,
            source: CodexUsageReader.defaultDescriptor.source,
            sourceDisplayName: CodexUsageReader.defaultDescriptor.sourceDisplayName,
            readAt: readAt ?? now
        )
    }

    public static func makeCodexSnapshot(
        now: Date,
        weeklyUsed: Double = 92.0,
        readAt: Date? = nil,
        weeklyResetsAt: Date? = nil,
        sessionUsed: Double? = nil,
        sessionResetsAt: Date? = nil,
        sessionResetAfterSeconds: Int = 0
    ) -> ProviderSnapshot {
        let resetAtUnix = Int64((weeklyResetsAt ?? now.addingTimeInterval(86400 * 3)).timeIntervalSince1970)
        let primaryWindow: String
        let secondaryWindow: String
        if let sessionUsed {
            let sessionResetUnix = Int64((sessionResetsAt ?? now.addingTimeInterval(3600)).timeIntervalSince1970)
            primaryWindow = """
            "primary_window": {
              "limit_window_seconds": 18000,
              "reset_after_seconds": \(sessionResetAfterSeconds),
              "reset_at": \(sessionResetUnix),
              "used_percent": \(Int(sessionUsed))
            }
            """
            secondaryWindow = """
            "secondary_window": {
              "limit_window_seconds": 604800,
              "reset_after_seconds": 0,
              "reset_at": \(resetAtUnix),
              "used_percent": \(Int(weeklyUsed))
            }
            """
        } else {
            primaryWindow = """
            "primary_window": {
              "limit_window_seconds": 604800,
              "reset_after_seconds": 0,
              "reset_at": \(resetAtUnix),
              "used_percent": \(Int(weeklyUsed))
            }
            """
            secondaryWindow = """
            "secondary_window": null
            """
        }
        let payload = """
        {
          "rate_limit": {
            "allowed": true,
            "limit_reached": false,
            \(primaryWindow),
            \(secondaryWindow)
          }
        }
        """
        let reading = try! CodexUsageDecoder.decode(
            Data(payload.utf8),
            expectedAccountScope: CredentialFingerprint(of: SecretString("acc_synthetic_test_account_0001"))
        )
        return ProviderSnapshot(
            provider: .codex,
            reading: reading,
            source: CodexUsageReader.defaultDescriptor.source,
            sourceDisplayName: CodexUsageReader.defaultDescriptor.sourceDisplayName,
            readAt: readAt ?? now.addingTimeInterval(-60)
        )
    }

    public static func makeCodexMultipleLimitsPopover(now: Date = fixtureCapturedAt) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.codex])
        let codexSnapshot = makeCodexMultipleLimitsSnapshot(now: now, readAt: now)
        statusItem.updateUI(states: [
            .codex: ProviderState(lastGood: codexSnapshot, status: .live)
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    public static func makeCodexCreditsSnapshot(now: Date = fixtureCapturedAt, readAt: Date? = nil) -> ProviderSnapshot {
        let baseSnapshot = makeCodexMultipleLimitsSnapshot(now: now, readAt: readAt)
        let readingWithCredits = ProviderReading(
            windows: baseSnapshot.windows,
            pools: baseSnapshot.pools,
            credits: .balance("514.4048152500")
        )
        return ProviderSnapshot(
            provider: .codex,
            reading: readingWithCredits,
            source: baseSnapshot.source,
            sourceDisplayName: baseSnapshot.sourceDisplayName,
            readAt: readAt ?? now
        )
    }

    public static func makeCodexCreditsPopover(now: Date = fixtureCapturedAt) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.codex])
        let codexSnapshot = makeCodexCreditsSnapshot(now: now, readAt: now)
        statusItem.updateUI(states: [
            .codex: ProviderState(lastGood: codexSnapshot, status: .live)
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    /// A failed Codex read after a good one 10 minutes earlier: the numbers are withdrawn, the balance stays, and
    /// the card's age line reads "Last successful read 10m ago" (Mark, 7 Oct 2026).
    public static func makeCodexCreditsFailedPopover(now: Date = fixtureCapturedAt) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.codex])
        let codexSnapshot = makeCodexCreditsSnapshot(now: now, readAt: now.addingTimeInterval(-600))
        statusItem.updateUI(states: [
            .codex: ProviderState(lastGood: codexSnapshot, status: .failed("Network request failed: offline (-1009)"))
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    public static func makeCodexFreeResetsSnapshot(
        now: Date = fixtureCapturedAt,
        readAt: Date? = nil,
        expiries: [Date] = [Date(timeIntervalSince1970: 1794004382.770)]
    ) -> ProviderSnapshot {
        let baseSnapshot = makeCodexMultipleLimitsSnapshot(now: now, readAt: readAt)
        let readingWithFreeResets = ProviderReading(
            windows: baseSnapshot.windows,
            pools: baseSnapshot.pools,
            credits: .balance("514.4048152500"),
            freeResets: .available(expiries: expiries)
        )
        return ProviderSnapshot(
            provider: .codex,
            reading: readingWithFreeResets,
            source: baseSnapshot.source,
            sourceDisplayName: baseSnapshot.sourceDisplayName,
            readAt: readAt ?? now
        )
    }

    public static func makeCodexFreeResetsPopover(now: Date = fixtureCapturedAt) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.codex])
        let codexSnapshot = makeCodexFreeResetsSnapshot(now: now, readAt: now)
        statusItem.updateUI(states: [
            .codex: ProviderState(lastGood: codexSnapshot, status: .live)
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    public static func makeClaudeCloudCreditSnapshot(
        now: Date = fixtureCapturedAt,
        readAt: Date? = nil,
        locked: Bool = false,
        remainingDollars: Double = 233.33147400000001
    ) -> ProviderSnapshot {
        let baseSnapshot = makeClaudeDesktopSnapshot(now: now, readAt: readAt)
        let expiry = ISO8601DateFormatter().date(from: "2026-11-05T07:59:00Z")!
        let credit = CloudCredit.granted(
            limitDollars: 300,
            remainingDollars: remainingDollars,
            expiresAt: expiry,
            locked: locked
        )
        let reading = ProviderReading(
            windows: baseSnapshot.windows,
            pools: baseSnapshot.pools,
            cloudCredit: credit
        )
        return ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: baseSnapshot.source,
            sourceDisplayName: baseSnapshot.sourceDisplayName,
            readAt: readAt ?? now
        )
    }

    public static func makeClaudeCloudCreditPopover(
        now: Date = fixtureCapturedAt,
        locked: Bool = false
    ) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude])
        let claudeSnapshot = makeClaudeCloudCreditSnapshot(now: now, readAt: now, locked: locked)
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: claudeSnapshot, status: .live)
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    public static func makeClaudeFreeResetSnapshot(
        now: Date = fixtureCapturedAt,
        readAt: Date? = nil,
        freeResets: FreeResets? = nil
    ) -> ProviderSnapshot {
        let baseSnapshot = makeClaudeCloudCreditSnapshot(now: now, readAt: readAt, locked: false)
        let reading = ProviderReading(
            windows: baseSnapshot.windows,
            pools: baseSnapshot.pools,
            freeResets: freeResets,
            cloudCredit: baseSnapshot.cloudCredit
        )
        return ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: baseSnapshot.source,
            sourceDisplayName: baseSnapshot.sourceDisplayName,
            readAt: readAt ?? now
        )
    }

    public static func makeClaudeFreeResetsUnreadableSnapshot() -> ProviderSnapshot {
        makeClaudeFreeResetSnapshot(
            now: fixtureCapturedAt,
            readAt: fixtureCapturedAt,
            freeResets: .unreadable("Network request failed: NSOSStatusErrorDomain (-9223372036854775808)")
        )
    }

    public static func makeClaudeFreeResetPopover(
        now: Date = fixtureCapturedAt
    ) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude])
        let expiry = ISO8601DateFormatter().date(from: "2026-10-22T16:00:00Z")!
        let claudeSnapshot = makeClaudeFreeResetSnapshot(now: now, readAt: now, freeResets: .available(expiries: [expiry]))
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: claudeSnapshot, status: .live)
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    public static func makeClaudePurchasedCreditPopover(
        now: Date = fixtureCapturedAt,
        cloudCreditRemaining: Double = 233.33147400000001
    ) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude])
        let expiry = ISO8601DateFormatter().date(from: "2026-10-22T16:00:00Z")!
        let baseSnapshot = makeClaudeCloudCreditSnapshot(now: now, readAt: now, locked: false, remainingDollars: cloudCreditRemaining)
        let reading = ProviderReading(
            windows: baseSnapshot.windows,
            pools: baseSnapshot.pools,
            freeResets: .available(expiries: [expiry]),
            cloudCredit: baseSnapshot.cloudCredit,
            monthlySpend: nil,
            purchasedCredit: .balance(minorUnits: 5492, exponent: 2, currency: "AUD")
        )
        let claudeSnapshot = ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: baseSnapshot.source,
            sourceDisplayName: baseSnapshot.sourceDisplayName,
            readAt: now
        )
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: claudeSnapshot, status: .live)
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    public static func makeThreeProvidersManyPoolsPopover(
        now: Date = fixtureCapturedAt,
        maxPopoverHeight: CGFloat = 600
    ) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex, .antigravity])
        let claudeSnapshot = makeClaudeSnapshot(now: now, sessionUsed: 42.0, weeklyUsed: 65.0)
        let agSnapshot = makeAntigravitySnapshot(
            now: now,
            gemini5hUsed: 20.0,
            geminiWeeklyUsed: 35.0,
            threeP5hUsed: 50.0,
            threePWeeklyUsed: 15.0
        )
        let codexSnapshot = makeCodexMultipleLimitsSnapshot(now: now, readAt: now)
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: claudeSnapshot, status: .live),
            .antigravity: ProviderState(lastGood: agSnapshot, status: .live),
            .codex: ProviderState(lastGood: codexSnapshot, status: .live)
        ])
        for pool in codexSnapshot.pools.map(\.pool) where pool != CodexUsageReader.defaultDescriptor.presentation.corePool {
            statusItem.togglePoolExpanded(provider: .codex, pool: pool)
        }
        for pool in agSnapshot.pools.map(\.pool) where pool != AntigravityUsageReader.defaultDescriptor.presentation.corePool {
            statusItem.togglePoolExpanded(provider: .antigravity, pool: pool)
        }
        return (SingleProviderPopoverView(model: statusItem, maxPopoverHeight: maxPopoverHeight), statusItem)
    }

    /// Three providers, all live and none low, for the README and portfolio image. Pools stay folded so all three
    /// cards fit without scrolling.
    public static func makeShowcasePopover(now: Date = fixtureCapturedAt) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex, .antigravity])
        let claude = makeClaudeSnapshot(
            now: now, sessionUsed: 28.0, weeklyUsed: 41.0,
            sessionResetsAt: now.addingTimeInterval(2 * 3600 + 41 * 60), weeklyResetsAt: now.addingTimeInterval(86400 * 4)
        )
        let codex = makeCodexSnapshot(
            now: now, weeklyUsed: 33.0, readAt: now, weeklyResetsAt: now.addingTimeInterval(86400 * 5 + 3600 * 6),
            sessionUsed: 12.0, sessionResetsAt: now.addingTimeInterval(3 * 3600 + 12 * 60)
        )
        let antigravity = makeAntigravitySnapshot(now: now, gemini5hUsed: 20.0, geminiWeeklyUsed: 35.0)
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: claude, status: .live),
            .codex: ProviderState(lastGood: codex, status: .live),
            .antigravity: ProviderState(lastGood: antigravity, status: .live)
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    /// Pace tick plan (2026-12-14), T7: a Codex card whose 5-hour window nobody has used, beside a started week. Codex
    /// rolls an unused window's reset forward on every read, so it shows as rolling: no reset line and no tick.
    public static func makeCodexUnusedSessionPopover(
        now: Date = fixtureCapturedAt,
        expandsDetails: Bool
    ) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.codex])
        let codex = makeCodexSnapshot(
            now: now, weeklyUsed: 33.0, readAt: now, weeklyResetsAt: now.addingTimeInterval(86400 * 5 + 3600 * 6),
            sessionUsed: 0.0, sessionResetsAt: now.addingTimeInterval(18_000), sessionResetAfterSeconds: 18_000
        )
        statusItem.updateUI(states: [.codex: ProviderState(lastGood: codex, status: .live)])
        if expandsDetails {
            statusItem.toggleResetTimesExpanded(provider: .codex)
        }
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    /// Pace tick plan (2026-12-14), T7: ticks at both ends. Claude's session resets in a minute, under the 142 s that
    /// puts the tick's centre less than 1 pt from the left of a 126.5 pt bar, so the left clamp holds it. Codex's week
    /// has its whole length left (less the fixture's 0.631 s, which the source's whole seconds drop), so the right
    /// clamp holds it (Neon, stage review S1).
    public static func makePaceTickEndsPopover(now: Date = fixtureCapturedAt) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex])
        let claude = makeClaudeSnapshot(
            now: now, sessionUsed: 28.0, weeklyUsed: 41.0,
            sessionResetsAt: now.addingTimeInterval(60), weeklyResetsAt: now.addingTimeInterval(86400 * 4)
        )
        let codex = makeCodexSnapshot(
            now: now, weeklyUsed: 2.0, readAt: now, weeklyResetsAt: now.addingTimeInterval(604_800),
            sessionUsed: 12.0, sessionResetsAt: now.addingTimeInterval(3 * 3600)
        )
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: claude, status: .live),
            .codex: ProviderState(lastGood: codex, status: .live)
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    /// Pace tick plan (2026-12-14), T7: ticks over amber and red fills, so the gap is checked on the warning colours.
    /// Each tick sits inside its fill: Claude's session 30% left (amber) with 10% of its time left, its week 10% left
    /// (red) with 5%, Codex's session 25% left (amber) with 20%, its week 12% left (red) with 6%.
    public static func makePaceTickOverWarningFillsPopover(now: Date = fixtureCapturedAt) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex])
        let claude = makeClaudeSnapshot(
            now: now, sessionUsed: 70.0, weeklyUsed: 90.0,
            sessionResetsAt: now.addingTimeInterval(1_800), weeklyResetsAt: now.addingTimeInterval(30_240)
        )
        let codex = makeCodexSnapshot(
            now: now, weeklyUsed: 88.0, readAt: now, weeklyResetsAt: now.addingTimeInterval(36_288),
            sessionUsed: 75.0, sessionResetsAt: now.addingTimeInterval(3_600)
        )
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: claude, status: .live),
            .codex: ProviderState(lastGood: codex, status: .live)
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func recordSample(
        to sampleLog: FileUsageSampleLog,
        provider: ProviderID,
        snapshot: ProviderSnapshot? = nil,
        outcome: String = UsageSample.liveOutcome,
        at time: Date
    ) throws {
        let sample = UsageSample(
            v: 1,
            t: time,
            provider: provider,
            outcome: outcome,
            snapshot: snapshot
        )
        try sampleLog.append(sample)
    }

    /// Writes `stretches` to a real switch log, reads it back and turns it into proven stretches, as History does
    /// (slice 2 plan, Task 6). The probe does not run `HistoryLoader`. A fixture the rules cannot prove stops the
    /// probe rather than rendering a picture of the wrong thing.
    private static func probeOffStretches(
        directory: URL,
        provider: ProviderID,
        stretches: [(from: Date, until: Date?)],
        span: HistorySpan,
        now: Date
    ) throws -> [ProviderID: [ProviderOffStretch]] {
        // A subfolder: the sample reader must not see the switch log.
        let log = FileProviderSwitchLog(directory: directory.appendingPathComponent("support", isDirectory: true))
        var seq = 0
        for stretch in stretches {
            seq += 1
            try log.append(ProviderSwitchRecord(t: stretch.from, provider: provider, on: false, seq: seq))
            if let until = stretch.until {
                seq += 1
                try log.append(ProviderSwitchRecord(t: until, provider: provider, on: true, seq: seq))
            }
        }
        let read = log.readSwitches()
        let proven = ProviderSwitchHistory.offStretches(
            records: read.records, provider: provider, currentlyOff: stretches.last?.until == nil, expectedSeq: seq,
            start: now.addingTimeInterval(-span.duration), end: now
        )
        guard !read.unreadable, read.skippedLines == 0, !proven.incomplete else {
            fatalError("probe: off fixture for \(provider.rawValue) did not read back complete")
        }
        return [provider: proven.stretches]
    }

    /// Codex weekly readings every five minutes while the fixture Mac is awake (07:00 to 19:00 UTC), none inside
    /// an off stretch.
    private static func recordCodexAwake(
        to sampleLog: FileUsageSampleLog,
        from start: Date,
        to end: Date,
        off: [(from: Date, until: Date?)]
    ) throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let weekLength: TimeInterval = 7 * 86400
        var t = Date(timeIntervalSince1970: ceil(start.timeIntervalSince1970 / 300) * 300)
        while t <= end {
            defer { t = t.addingTimeInterval(300) }
            guard (7..<19).contains(utc.component(.hour, from: t)),
                  !off.contains(where: { $0.from <= t && ($0.until.map { t < $0 } ?? true) }) else { continue }
            let weekStart = floor(t.timeIntervalSince1970 / weekLength) * weekLength
            let snapshot = makeCodexSnapshot(
                now: t,
                weeklyUsed: 6.0 + 88.0 * (t.timeIntervalSince1970 - weekStart) / weekLength,
                readAt: t,
                weeklyResetsAt: Date(timeIntervalSince1970: weekStart + weekLength)
            )
            try recordSample(to: sampleLog, provider: .codex, snapshot: snapshot, at: t)
        }
    }

    public static func makeHistoryPopover(
        now: Date = Date(timeIntervalSince1970: fixedTimestamp),
        span: HistorySpan = .day,
        scenario: String = "popover_history_24h"
    ) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        do {
            return try buildHistoryPopover(now: now, span: span, scenario: scenario)
        } catch {
            FileHandle.standardError.write(Data("probe: History scenario \(scenario) failed: \(error)\n".utf8))
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            statusItem.setHistoryStateForProbe(.unreadable, span: span)
            return (SingleProviderPopoverView(model: statusItem), statusItem)
        }
    }

    private static func buildHistoryPopover(
        now: Date,
        span: HistorySpan,
        scenario: String
    ) throws -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        if scenario == "popover_history_loading" {
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            statusItem.setHistoryStateForProbe(.loading, span: span)
            return (SingleProviderPopoverView(model: statusItem), statusItem)
        }

        if scenario == "popover_history_no_history" {
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            let missingDir = FileManager.default.temporaryDirectory.appendingPathComponent("probe-missing-\(UUID().uuidString)")
            let reader = FileUsageHistoryReader(directory: missingDir)
            let readResult = reader.read(span: span, now: now)
            let state = UsageHistoryBuilder.state(
                read: readResult,
                span: span,
                now: now,
                registered: statusItem.historyInputs().registered,
                known: statusItem.historyInputs().known
            )
            statusItem.setHistoryStateForProbe(state, span: span)
            return (SingleProviderPopoverView(model: statusItem), statusItem)
        }

        if scenario == "popover_history_switch_not_recorded" {
            // F3 plan, `state` row 4: no samples, and Codex's first Off click was not written. The setting says off
            // and the saved count says 1, but the switch log is empty. Runs the loader's own fold.
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("probe-lost-\(UUID().uuidString)")
            let base = statusItem.historyInputs()
            let inputs = HistoryInputs(registered: base.registered, known: base.known, off: [.codex],
                                       expectedSeq: [.codex: 1])
            let evidence = HistoryLoader.offStretches(FileProviderSwitchLog(directory: dir).readSwitches(),
                                                      inputs: inputs, span: span, now: now)
            guard evidence.notRecorded, !evidence.readFailed, evidence.stretches.isEmpty else {
                fatalError("probe: lost-click fixture did not read back as a lost click")
            }
            let state = UsageHistoryBuilder.state(
                read: FileUsageHistoryReader(directory: dir).read(span: span, now: now),
                span: span,
                now: now,
                registered: inputs.registered,
                known: inputs.known,
                offStretches: evidence.stretches,
                switchLogUnreadable: evidence.readFailed,
                switchNotRecorded: evidence.notRecorded
            )
            statusItem.setHistoryStateForProbe(state, span: span)
            return (SingleProviderPopoverView(model: statusItem), statusItem)
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("probe-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        if scenario == "popover_history_unreadable" {
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            let todayName = "samples-" + FileUsageSampleLog.dayFormatter.string(from: now) + ".jsonl"
            let fileURL = tempDir.appendingPathComponent(todayName)
            try Data("{\"invalid\":true}\n{\"broken\":1}\n".utf8).write(to: fileURL)
            let reader = FileUsageHistoryReader(directory: tempDir)
            let readResult = reader.read(span: span, now: now)
            let state = UsageHistoryBuilder.state(
                read: readResult,
                span: span,
                now: now,
                registered: statusItem.historyInputs().registered,
                known: statusItem.historyInputs().known
            )
            statusItem.setHistoryStateForProbe(state, span: span)
            return (SingleProviderPopoverView(model: statusItem), statusItem)
        }

        if scenario == "popover_history_partial" {
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            let sampleLog = FileUsageSampleLog(directory: tempDir)
            let claudeSnap = makeClaudeSnapshot(now: now, sessionUsed: 30.0, weeklyUsed: 40.0)
            try recordSample(to: sampleLog, provider: .claude, snapshot: claudeSnap, at: now.addingTimeInterval(-3600))
            try recordSample(to: sampleLog, provider: .claude, snapshot: claudeSnap, at: now.addingTimeInterval(-1800))
            let todayName = "samples-" + FileUsageSampleLog.dayFormatter.string(from: now) + ".jsonl"
            let fileURL = tempDir.appendingPathComponent(todayName)
            let handle = try FileHandle(forWritingTo: fileURL)
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: Data("{\"corrupt\":true}\n".utf8))
            try handle.close()
            let reader = FileUsageHistoryReader(directory: tempDir)
            let readResult = reader.read(span: span, now: now)
            let state = UsageHistoryBuilder.state(
                read: readResult,
                span: span,
                now: now,
                registered: statusItem.historyInputs().registered,
                known: statusItem.historyInputs().known
            )
            statusItem.setHistoryStateForProbe(state, span: span)
            return (SingleProviderPopoverView(model: statusItem), statusItem)
        }

        if scenario == "popover_history_equal_times" {
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            let sampleLog = FileUsageSampleLog(directory: tempDir)
            let tRead = now.addingTimeInterval(-3600)
            let snap1 = makeClaudeSnapshot(now: now, sessionUsed: 20.0, weeklyUsed: 40.0)
            let snap2 = makeClaudeSnapshot(now: now, sessionUsed: 35.0, weeklyUsed: 45.0)
            try recordSample(to: sampleLog, provider: .claude, snapshot: snap1, at: tRead)
            try recordSample(to: sampleLog, provider: .claude, snapshot: snap2, at: tRead)

            let tFail = now.addingTimeInterval(-1800)
            try recordSample(to: sampleLog, provider: .claude, outcome: "transport", at: tFail)
            try recordSample(to: sampleLog, provider: .claude, outcome: "timedOut", at: tFail)

            let reader = FileUsageHistoryReader(directory: tempDir)
            let readResult = reader.read(span: span, now: now)
            let state = UsageHistoryBuilder.state(
                read: readResult,
                span: span,
                now: now,
                registered: statusItem.historyInputs().registered,
                known: statusItem.historyInputs().known
            )
            statusItem.setHistoryStateForProbe(state, span: span)
            return (SingleProviderPopoverView(model: statusItem), statusItem)
        }

        if scenario == "popover_history_empty_provider" {
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            let sampleLog = FileUsageSampleLog(directory: tempDir)
            let claudeSnap = makeClaudeSnapshot(now: now, sessionUsed: 25.0, weeklyUsed: 30.0)
            let codexSnap = makeCodexSnapshot(now: now, weeklyUsed: 20.0)
            try recordSample(to: sampleLog, provider: .claude, snapshot: claudeSnap, at: now.addingTimeInterval(-7200))
            try recordSample(to: sampleLog, provider: .codex, snapshot: codexSnap, at: now.addingTimeInterval(-3600))

            let reader = FileUsageHistoryReader(directory: tempDir)
            let readResult = reader.read(span: span, now: now)
            let state = UsageHistoryBuilder.state(
                read: readResult,
                span: span,
                now: now,
                registered: statusItem.historyInputs().registered,
                known: statusItem.historyInputs().known
            )
            statusItem.setHistoryStateForProbe(state, span: span)
            return (SingleProviderPopoverView(model: statusItem), statusItem)
        }

        if scenario == "popover_history_unknown_provider" {
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            let sampleLog = FileUsageSampleLog(directory: tempDir)
            let zetaID = try! ProviderID(validating: "zeta")
            let zetaPool = try! QuotaPool(validating: "zeta.core")
            let zetaWin = UsageWindow(
                id: try! WindowID(validating: "zeta.session"),
                pool: zetaPool,
                period: .session,
                displayLabel: "Session",
                used: try! Percentage(used: 45),
                resetsAt: now.addingTimeInterval(3600),
                length: 5 * 60 * 60
            )
            let zetaSnap = ProviderSnapshot(
                provider: zetaID,
                reading: ProviderReading(windows: [zetaWin], pools: [QuotaPoolInfo(pool: zetaPool, displayName: "Core")]),
                source: try! SourceID(validating: "zeta.source"),
                sourceDisplayName: "Zeta Source",
                readAt: now.addingTimeInterval(-3600)
            )
            try recordSample(to: sampleLog, provider: zetaID, snapshot: zetaSnap, at: now.addingTimeInterval(-3600))
            try recordSample(to: sampleLog, provider: zetaID, outcome: "transport", at: now.addingTimeInterval(-1800))
            try recordSample(to: sampleLog, provider: zetaID, outcome: "transport", at: now.addingTimeInterval(-900))

            let reader = FileUsageHistoryReader(directory: tempDir)
            let readResult = reader.read(span: span, now: now)
            let state = UsageHistoryBuilder.state(
                read: readResult,
                span: span,
                now: now,
                registered: statusItem.historyInputs().registered,
                known: statusItem.historyInputs().known
            )
            statusItem.setHistoryStateForProbe(state, span: span)
            return (SingleProviderPopoverView(model: statusItem), statusItem)
        }

        if scenario.hasPrefix("popover_history_five_providers") {
            let pD = try! ProviderID(validating: "spark")
            let pE = try! ProviderID(validating: "copilot")
            let poolD = try! QuotaPool(validating: "spark.main")
            let poolE = try! QuotaPool(validating: "copilot.main")
            let descD = try! ReaderDescriptor(
                provider: pD,
                presentation: ProviderPresentation(displayName: "Spark", compactLabel: "SP", accessibilityName: "Spark", corePool: poolD),
                source: try! SourceID(validating: "spark.src"),
                sourceDisplayName: "Spark",
                cost: .free,
                pollInterval: 300,
                minimumInterval: 30
            )
            let descE = try! ReaderDescriptor(
                provider: pE,
                presentation: ProviderPresentation(displayName: "Copilot", compactLabel: "CP", accessibilityName: "Copilot", corePool: poolE),
                source: try! SourceID(validating: "copilot.src"),
                sourceDisplayName: "Copilot",
                cost: .free,
                pollInterval: 300,
                minimumInterval: 30
            )
            let (statusItem, _, _) = makeHarness(
                now: now,
                pinned: [.claude, .codex, .antigravity, pD, pE],
                extraDescriptors: [descD, descE]
            )
            let (_, quotaFixture) = makeThreeProvidersManyPoolsPopover(now: now)
            statusItem.updateUI(states: quotaFixture.currentStates)
            let sampleLog = FileUsageSampleLog(directory: tempDir)
            let t1 = now.addingTimeInterval(-3600)
            let t2 = now.addingTimeInterval(-1800)
            let claudeSnap = makeClaudeSnapshot(now: now, sessionUsed: 30.0, weeklyUsed: 40.0)
            let codexSnap = makeCodexSnapshot(now: now, weeklyUsed: 35.0)
            let agSnap = makeAntigravitySnapshot(now: now, gemini5hUsed: 25.0, geminiWeeklyUsed: 35.0)

            let winD = UsageWindow(id: try! WindowID(validating: "spark.win"), pool: poolD, period: .session, displayLabel: "Session", used: try! Percentage(used: 20), resetsAt: now.addingTimeInterval(3600), length: 5 * 60 * 60)
            let snapD = ProviderSnapshot(provider: pD, reading: ProviderReading(windows: [winD], pools: []), source: descD.source, sourceDisplayName: "Spark", readAt: t1)

            let winE = UsageWindow(id: try! WindowID(validating: "copilot.win"), pool: poolE, period: .weekly, displayLabel: "Weekly", used: try! Percentage(used: 55), resetsAt: now.addingTimeInterval(86400 * 3), length: 7 * 24 * 60 * 60)
            let snapE = ProviderSnapshot(provider: pE, reading: ProviderReading(windows: [winE], pools: []), source: descE.source, sourceDisplayName: "Copilot", readAt: t2)

            for t in [t1, t2] {
                try recordSample(to: sampleLog, provider: .claude, snapshot: claudeSnap, at: t)
                try recordSample(to: sampleLog, provider: .codex, snapshot: codexSnap, at: t)
                try recordSample(to: sampleLog, provider: .antigravity, snapshot: agSnap, at: t)
                try recordSample(to: sampleLog, provider: pD, snapshot: snapD, at: t)
                try recordSample(to: sampleLog, provider: pE, snapshot: snapE, at: t)
            }

            let reader = FileUsageHistoryReader(directory: tempDir)
            let readResult = reader.read(span: span, now: now)
            let state = UsageHistoryBuilder.state(
                read: readResult,
                span: span,
                now: now,
                registered: statusItem.historyInputs().registered,
                known: statusItem.historyInputs().known
            )
            statusItem.setHistoryStateForProbe(state, span: span)
            return (SingleProviderPopoverView(model: statusItem), statusItem)
        }

        if scenario == "popover_history_off_session_only_7d" {
            // Codex F4 on plan v1, first branch: only session lines, hidden at 7d, no failures, one closed stretch.
            // The row must take the chart branch so the band shows.
            let pSpark = try ProviderID(validating: "spark")
            let poolSpark = try QuotaPool(validating: "spark.main")
            let descSpark = try ReaderDescriptor(
                provider: pSpark,
                presentation: ProviderPresentation(displayName: "Spark", compactLabel: "SP", accessibilityName: "Spark", corePool: poolSpark),
                source: try SourceID(validating: "spark.src"),
                sourceDisplayName: "Spark",
                cost: .free,
                pollInterval: 300,
                minimumInterval: 30
            )
            let (statusItem, _, _) = makeHarness(now: now, pinned: [pSpark], extraDescriptors: [descSpark])
            let sampleLog = FileUsageSampleLog(directory: tempDir)
            let winSpark = try UsageWindow(
                id: try WindowID(validating: "spark.win"),
                pool: poolSpark,
                period: .session,
                displayLabel: "Session",
                used: try Percentage(used: 28),
                resetsAt: now.addingTimeInterval(3600),
                length: 5 * 60 * 60
            )
            for hoursAgo in stride(from: 1.0, through: 40.0, by: 0.5) {
                let t = now.addingTimeInterval(-hoursAgo * 3600)
                let snapshot = ProviderSnapshot(provider: pSpark, reading: ProviderReading(windows: [winSpark], pools: []),
                                                source: descSpark.source, sourceDisplayName: "Spark", readAt: t)
                try recordSample(to: sampleLog, provider: pSpark, snapshot: snapshot, at: t)
            }
            let off = try probeOffStretches(
                directory: tempDir, provider: pSpark,
                stretches: [(from: now.addingTimeInterval(-4 * 86400), until: now.addingTimeInterval(-3 * 86400))],
                span: span, now: now
            )
            let readResult = FileUsageHistoryReader(directory: tempDir).read(span: span, now: now)
            let state = UsageHistoryBuilder.state(read: readResult, span: span, now: now,
                                                  registered: statusItem.historyInputs().registered,
                                                  known: statusItem.historyInputs().known, offStretches: off)
            statusItem.setHistoryStateForProbe(state, span: span)
            return (SingleProviderPopoverView(model: statusItem), statusItem)
        }

        // Standard timeline generation for 24h, 7d, 30d, recording_since and the 24h off scenarios.
        let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
        let sampleLog = FileUsageSampleLog(directory: tempDir)
        let spanDuration: TimeInterval = scenario.hasPrefix("popover_history_off_") ? span.duration
            : scenario == "popover_history_24h" ? 86400
            : scenario == "popover_history_7d" ? 7 * 86400
            : scenario == "popover_history_recording_since" ? 5 * 86400
            : 30 * 86400
        let startTime = now.addingTimeInterval(-spanDuration)
        let cadence: TimeInterval = 300
        let sampleCount = Int(spanDuration / cadence)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let nowEpoch = now.timeIntervalSince1970
        let utcDayStart = floor(nowEpoch / 86400) * 86400
        let samplePhase = nowEpoch.truncatingRemainder(dividingBy: cadence)
        func awakeSample(hour: Int, daysAgo: Int = 0) -> Date {
            Date(timeIntervalSince1970: utcDayStart - Double(daysAgo * 86400) + Double(hour * 3600) + samplePhase)
        }
        let failureSamples: [(provider: ProviderID, at: Date, outcome: String)] = [
            (provider: .claude, at: awakeSample(hour: 10), outcome: "cancelled"),
            (provider: .codex, at: awakeSample(hour: 11), outcome: "transport"),
            (provider: .codex, at: awakeSample(hour: 18, daysAgo: 1), outcome: "transport"),
            (provider: .antigravity, at: awakeSample(hour: 16, daysAgo: 2), outcome: "timedOut")
        ]
        func failureOutcome(for provider: ProviderID, at time: Date) -> String? {
            failureSamples.first {
                $0.provider == provider && abs($0.at.timeIntervalSince(time)) < 0.5
            }?.outcome
        }
        // Slice 2: Codex off stretches. A provider that is off records nothing, so its samples stop.
        let codexOff: [(from: Date, until: Date?)]
        switch scenario {
        case "popover_history_off_stretch", "popover_history_off_partial_no_samples":
            codexOff = [(from: awakeSample(hour: 8), until: awakeSample(hour: 10))]
        case "popover_history_off_whole_span":
            codexOff = [(from: now.addingTimeInterval(-3 * 86400), until: nil)]
        default:
            codexOff = []
        }
        // Codex F4 on plan v1, second branch: no Codex samples at all in the span, and one closed stretch.
        let codexSilent = scenario == "popover_history_off_partial_no_samples"
        func codexRecords(at t: Date) -> Bool {
            !codexSilent && !codexOff.contains { $0.from <= t && ($0.until.map { t < $0 } ?? true) }
        }

        for stepIndex in 0...sampleCount {
            let t = startTime.addingTimeInterval(Double(stepIndex) * cadence)
            let hour = utc.component(.hour, from: t)
            guard (7..<19).contains(hour) else { continue }

            let epoch = t.timeIntervalSince1970
            let sessionLength: TimeInterval = 5 * 3600
            let sessionStart = floor(epoch / sessionLength) * sessionLength
            let sessionEnd = sessionStart + sessionLength
            let sessionProgress = (epoch - sessionStart) / sessionLength
            let sessionUsed = 8.0 + 84.0 * sessionProgress

            let weekLength: TimeInterval = 7 * 86400
            let weekStart = floor(epoch / weekLength) * weekLength
            let weekEnd = weekStart + weekLength
            let weekProgress = (epoch - weekStart) / weekLength
            let weeklyUsed = 6.0 + 88.0 * weekProgress

            if let outcome = failureOutcome(for: .claude, at: t) {
                try recordSample(to: sampleLog, provider: .claude, outcome: outcome, at: t)
            } else {
                let snapshot = makeClaudeSnapshot(
                    now: t,
                    sessionUsed: sessionUsed,
                    weeklyUsed: weeklyUsed,
                    readAt: t,
                    sessionResetsAt: Date(timeIntervalSince1970: sessionEnd),
                    weeklyResetsAt: Date(timeIntervalSince1970: weekEnd)
                )
                try recordSample(to: sampleLog, provider: .claude, snapshot: snapshot, at: t)
            }

            if !codexRecords(at: t) {
                // Off, or the silent fixture: nothing recorded.
            } else if let outcome = failureOutcome(for: .codex, at: t) {
                try recordSample(to: sampleLog, provider: .codex, outcome: outcome, at: t)
            } else {
                let snapshot = makeCodexSnapshot(
                    now: t,
                    weeklyUsed: weeklyUsed,
                    readAt: t,
                    weeklyResetsAt: Date(timeIntervalSince1970: weekEnd)
                )
                try recordSample(to: sampleLog, provider: .codex, snapshot: snapshot, at: t)
            }

            if let outcome = failureOutcome(for: .antigravity, at: t) {
                try recordSample(to: sampleLog, provider: .antigravity, outcome: outcome, at: t)
            } else {
                let snapshot = makeAntigravitySnapshot(
                    now: t,
                    gemini5hUsed: sessionUsed,
                    geminiWeeklyUsed: weeklyUsed,
                    threeP5hUsed: 50.0,
                    threePWeeklyUsed: 20.0,
                    readAt: t,
                    gemini5hResetsAt: Date(timeIntervalSince1970: sessionEnd),
                    geminiWeeklyResetsAt: Date(timeIntervalSince1970: weekEnd),
                    threeP5hResetsAt: Date(timeIntervalSince1970: sessionEnd),
                    threePWeeklyResetsAt: Date(timeIntervalSince1970: weekEnd)
                )
                try recordSample(to: sampleLog, provider: .antigravity, snapshot: snapshot, at: t)
            }
        }

        let off = codexOff.isEmpty ? [:]
            : try probeOffStretches(directory: tempDir, provider: .codex, stretches: codexOff, span: span, now: now)
        let reader = FileUsageHistoryReader(directory: tempDir)
        let readResult = reader.read(span: span, now: now)
        let state = UsageHistoryBuilder.state(
            read: readResult,
            span: span,
            now: now,
            registered: statusItem.historyInputs().registered,
            known: statusItem.historyInputs().known,
            offStretches: off
        )
        if scenario == "popover_history_30d_all_lines" {
            statusItem.setHistoryAllLinesForProbe()
        }
        statusItem.setHistoryStateForProbe(state, span: span)
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    static let daysRealHistoryVariable = "QUOTA_FINCH_PROBE_HISTORY"

    /// The Days grids (usage heatmap plan, Task 4 Step 5). One Claude weekly window over the 30-day span, in local days
    /// of the probe Mac's zone. Days 1 and 2 have no reading and day 3's readings start at 12:00. The rest hold, in
    /// order: a zero-use day (12th), a no-readings day (16th), a gap across midnight with use (17th), a whole day off
    /// (19th), a drop and a rise back (21st), a day over 100% from an early reset (26th), and today partway. The hover
    /// scenarios check their day's kind first, so a fixture change cannot render a picture of the wrong day.
    private static func buildDaysWindow(now: Date, scenario: String, tempDir: URL) throws -> (AnyView, CoordinatorStatusItem) {
        if scenario == "history_window_days_session_only" {
            let (view, statusItem) = try buildHistoryWindow(now: now, span: .month, scenario: "history_window_session_only_7d")
            statusItem.selectHistoryWindowChoice(.days)
            return (view, statusItem)
        }
        let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
        if scenario.hasPrefix("history_window_days_real_") {
            guard let folder = ProcessInfo.processInfo.environment[daysRealHistoryVariable] else {
                fatalError("\(scenario): \(daysRealHistoryVariable) is not set")
            }
            let provider = try ProviderID(validating: String(scenario.dropFirst("history_window_days_real_".count)))
            let realNow = Date()
            let read = FileUsageHistoryReader(directory: URL(fileURLWithPath: folder, isDirectory: true)).read(span: .month, now: realNow)
            let state = UsageHistoryBuilder.state(read: read, span: .month, now: realNow,
                                                  registered: statusItem.historyInputs().registered,
                                                  known: statusItem.historyInputs().known)
            statusItem.selectHistoryWindowProvider(provider)
            statusItem.selectHistoryWindowChoice(.days)
            statusItem.windowHistory.setStateForProbe(state, span: .month)
            return (AnyView(HistoryWindowView(model: statusItem, history: statusItem.windowHistory)), statusItem)
        }

        let calendar = Calendar.current
        let day0 = calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: now))!
        func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
            calendar.date(byAdding: DateComponents(day: day, hour: hour, minute: minute), to: day0)!
        }
        // Each run is readings every five minutes, rising evenly from one value to another, with one reset time.
        // Resets: 17th 10:00 (scheduled), 24th 10:00 (scheduled), 26th 14:00 (early), 2nd 14:00 (scheduled).
        struct Run { let from: Date; let to: Date; let used: (Double, Double); let resetsAt: Date }
        var runs: [Run] = []
        func day(_ d: Int, _ used: (Double, Double), resetsAt: Date, from: (Int, Int) = (8, 0), to: (Int, Int) = (22, 0)) {
            runs.append(Run(from: at(d, from.0, from.1), to: at(d, to.0, to.1), used: used, resetsAt: resetsAt))
        }
        let resetA = at(9, 10), resetB = at(16, 10), resetC = at(23, 10), resetD = at(25, 14), resetE = at(32, 14)
        day(2, (20, 24), resetsAt: resetA, from: (12, 0))       // readings start partway through day 3
        day(3, (24, 34), resetsAt: resetA)
        day(4, (34, 34), resetsAt: resetA)                      // zero use
        day(5, (34, 52), resetsAt: resetA)
        day(6, (52, 87), resetsAt: resetA)
        day(7, (87, 93), resetsAt: resetA)
        // Day 8: no readings. Day 9 opens 3 points higher: a gap across midnight with use.
        day(9, (96, 96), resetsAt: resetA, to: (9, 55))
        day(9, (0, 12), resetsAt: resetB, from: (10, 5))
        day(10, (12, 21), resetsAt: resetB)
        // Day 11: off from 22:30 the day before to 07:30 the day after.
        day(12, (21, 35), resetsAt: resetB)
        day(13, (35, 38), resetsAt: resetB, to: (12, 55))       // then the reading drops 5 and comes back
        day(13, (33, 33.2), resetsAt: resetB, from: (13, 0), to: (13, 30))
        day(13, (38.5, 43), resetsAt: resetB, from: (13, 35))
        day(14, (43, 63), resetsAt: resetB)
        day(15, (63, 70), resetsAt: resetB)
        day(16, (70, 70), resetsAt: resetB, to: (9, 55))
        day(16, (0, 15), resetsAt: resetC, from: (10, 5))
        day(17, (15, 37), resetsAt: resetC)
        day(18, (37, 56), resetsAt: resetC, to: (13, 55))       // 19 before an early reset
        day(18, (0, 85), resetsAt: resetD, from: (14, 0), to: (23, 55))   // and 85 after it
        for (d, used) in [(19, (85.0, 87.0)), (20, (87, 92)), (21, (92, 95)), (22, (95, 96)), (23, (96, 96)), (24, (96, 98))] {
            day(d, used, resetsAt: resetD)
        }
        day(25, (98, 98), resetsAt: resetD, to: (13, 55))
        day(25, (0, 11), resetsAt: resetE, from: (14, 5))
        for (d, used) in [(26, (11.0, 27.0)), (27, (27, 57)), (28, (57, 69)), (29, (69, 77))] {
            day(d, used, resetsAt: resetE)
        }

        let sampleLog = FileUsageSampleLog(directory: tempDir)
        // A Codex reading two days before the span, so recording began before it and day 1 is a full grid day.
        try recordSample(to: sampleLog, provider: .codex,
                         snapshot: makeCodexSnapshot(now: day0.addingTimeInterval(-2 * 86400), readAt: day0.addingTimeInterval(-2 * 86400)),
                         at: day0.addingTimeInterval(-2 * 86400))
        for run in runs {
            let steps = Int(run.to.timeIntervalSince(run.from) / 300)
            for i in 0...steps {
                let t = run.from.addingTimeInterval(Double(i) * 300)
                guard t <= now else { break }
                let used = run.used.0 + (run.used.1 - run.used.0) * Double(i) / Double(max(steps, 1))
                let snapshot = makeClaudeSnapshotWeeklyOnly(now: t, weeklyUsed: (used * 100).rounded() / 100, readAt: t, weeklyResetsAt: run.resetsAt)
                try recordSample(to: sampleLog, provider: .claude, snapshot: snapshot, at: t)
            }
        }
        let off = try probeOffStretches(directory: tempDir, provider: .claude,
                                        stretches: [(from: at(10, 22, 30), until: at(12, 7, 30))], span: .month, now: now)
        let read = FileUsageHistoryReader(directory: tempDir).read(span: .month, now: now)
        let state = UsageHistoryBuilder.state(read: read, span: .month, now: now,
                                              registered: statusItem.historyInputs().registered,
                                              known: statusItem.historyInputs().known, offStretches: off)
        statusItem.selectHistoryWindowProvider(.claude)
        statusItem.selectHistoryWindowChoice(.days)
        statusItem.windowHistory.setStateForProbe(state, span: .month)

        let hovers: [String: (day: Int, check: (DayUseKind) -> Bool)] = [
            "history_window_days_hover": (18, { if case .used(let a) = $0 { return abs(a.percent - 104) < 0.5 } else { return false } }),
            "history_window_days_hover_doubt": (13, { if case .used(let a) = $0 { return a.doubtful > 4.5 } else { return false } }),
            "history_window_days_hover_start": (2, { if case .startsMidDay = $0 { return true } else { return false } })
        ]
        var hover: Date?
        if let target = hovers[scenario] {
            guard case .loaded(let h) = state, let claude = h.providers.first(where: { $0.provider == .claude }),
                  let grid = DailyUsage.providerDays(claude, history: h, calendar: calendar).first,
                  let kind = grid.days.first(where: { $0.start == at(target.day, 0) })?.kind, target.check(kind) else {
                fatalError("\(scenario): precondition failed: day \(target.day) is not the day this render is meant to show")
            }
            hover = at(target.day, 12)
        }
        return (AnyView(HistoryWindowView(model: statusItem, history: statusItem.windowHistory, initialHover: hover)), statusItem)
    }

    public static func makeHistoryWindow(
        now: Date = fixtureCapturedAt,
        span: HistorySpan = .day,
        scenario: String = "history_window_24h"
    ) -> (AnyView, CoordinatorStatusItem) {
        do {
            return try buildHistoryWindow(now: now, span: span, scenario: scenario)
        } catch {
            FileHandle.standardError.write(Data("probe: History window scenario \(scenario) failed: \(error)\n".utf8))
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            statusItem.windowHistory.setStateForProbe(.unreadable, span: span)
            return (AnyView(HistoryWindowView(model: statusItem, history: statusItem.windowHistory)), statusItem)
        }
    }

    private static func buildHistoryWindow(
        now: Date,
        span: HistorySpan,
        scenario: String
    ) throws -> (AnyView, CoordinatorStatusItem) {
        if scenario == "history_window_no_history" {
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            let missingDir = FileManager.default.temporaryDirectory.appendingPathComponent("probe-missing-win-\(UUID().uuidString)")
            let reader = FileUsageHistoryReader(directory: missingDir)
            let readResult = reader.read(span: span, now: now)
            let state = UsageHistoryBuilder.state(
                read: readResult,
                span: span,
                now: now,
                registered: statusItem.historyInputs().registered,
                known: statusItem.historyInputs().known
            )
            statusItem.selectHistoryWindowProvider(.claude)
            statusItem.windowHistory.setStateForProbe(state, span: span)
            return (AnyView(HistoryWindowView(model: statusItem, history: statusItem.windowHistory)), statusItem)
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("probe-history-win-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        if scenario.hasPrefix("history_window_days") {
            return try buildDaysWindow(now: now, scenario: scenario, tempDir: tempDir)
        }

        if scenario == "history_window_partial" {
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("probe-history-win-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: tempDir)
            }

            let sampleLog = FileUsageSampleLog(directory: tempDir)
            let spanDuration: TimeInterval = 86400
            let cadence: TimeInterval = 300
            let sampleCount = Int(spanDuration / cadence)
            let startTime = now.addingTimeInterval(-spanDuration)

            for stepIndex in 0...sampleCount {
                let t = startTime.addingTimeInterval(Double(stepIndex) * cadence)
                let snapshot = makeClaudeSnapshot(now: t, sessionUsed: 30.0, weeklyUsed: 40.0, readAt: t)
                try recordSample(to: sampleLog, provider: .claude, snapshot: snapshot, at: t)
            }

            let todayName = "samples-" + FileUsageSampleLog.dayFormatter.string(from: now) + ".jsonl"
            let fileURL = tempDir.appendingPathComponent(todayName)
            let handle = try FileHandle(forWritingTo: fileURL)
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: Data("{\"corrupt\":true}\n".utf8))
            try handle.close()

            let reader = FileUsageHistoryReader(directory: tempDir)
            let readResult = reader.read(span: span, now: now)
            let state = UsageHistoryBuilder.state(
                read: readResult,
                span: span,
                now: now,
                registered: statusItem.historyInputs().registered,
                known: statusItem.historyInputs().known
            )
            statusItem.selectHistoryWindowProvider(.claude)
            statusItem.windowHistory.setStateForProbe(state, span: span)
            return (AnyView(HistoryWindowView(model: statusItem, history: statusItem.windowHistory)), statusItem)
        }

        if scenario == "history_window_unknown_provider" {
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            let sampleLog = FileUsageSampleLog(directory: tempDir)
            let zetaID = try! ProviderID(validating: "zeta")
            let zetaPool = try! QuotaPool(validating: "zeta.core")
            let zetaWin = UsageWindow(
                id: try! WindowID(validating: "zeta.session"),
                pool: zetaPool,
                period: .session,
                displayLabel: "Session",
                used: try! Percentage(used: 45),
                resetsAt: now.addingTimeInterval(3600),
                length: 5 * 60 * 60
            )
            let zetaSnap = ProviderSnapshot(
                provider: zetaID,
                reading: ProviderReading(windows: [zetaWin], pools: [QuotaPoolInfo(pool: zetaPool, displayName: "Core")]),
                source: try! SourceID(validating: "zeta.source"),
                sourceDisplayName: "Zeta Source",
                readAt: now.addingTimeInterval(-3600)
            )
            try recordSample(to: sampleLog, provider: zetaID, snapshot: zetaSnap, at: now.addingTimeInterval(-3600))
            try recordSample(to: sampleLog, provider: zetaID, outcome: "transport", at: now.addingTimeInterval(-1800))
            try recordSample(to: sampleLog, provider: zetaID, outcome: "transport", at: now.addingTimeInterval(-900))

            let reader = FileUsageHistoryReader(directory: tempDir)
            let readResult = reader.read(span: span, now: now)
            let state = UsageHistoryBuilder.state(
                read: readResult,
                span: span,
                now: now,
                registered: statusItem.historyInputs().registered,
                known: statusItem.historyInputs().known
            )
            statusItem.selectHistoryWindowProvider(zetaID)
            statusItem.windowHistory.setStateForProbe(state, span: span)
            return (AnyView(HistoryWindowView(model: statusItem, history: statusItem.windowHistory)), statusItem)
        }

        if scenario == "history_window_session_only_7d" {
            let pSpark = try! ProviderID(validating: "spark")
            let poolSpark = try! QuotaPool(validating: "spark.main")
            let descSpark = try! ReaderDescriptor(
                provider: pSpark,
                presentation: ProviderPresentation(displayName: "Spark", compactLabel: "SP", accessibilityName: "Spark", corePool: poolSpark),
                source: try! SourceID(validating: "spark.src"),
                sourceDisplayName: "Spark",
                cost: .free,
                pollInterval: 300,
                minimumInterval: 30
            )
            let (statusItem, _, _) = makeHarness(
                now: now,
                pinned: [.claude, .codex, .antigravity, pSpark],
                extraDescriptors: [descSpark]
            )
            let sampleLog = FileUsageSampleLog(directory: tempDir)
            let winSpark = UsageWindow(
                id: try! WindowID(validating: "spark.win"),
                pool: poolSpark,
                period: .session,
                displayLabel: "Session",
                used: try! Percentage(used: 28),
                resetsAt: now.addingTimeInterval(3600),
                length: 5 * 60 * 60
            )
            let snapSpark = ProviderSnapshot(
                provider: pSpark,
                reading: ProviderReading(windows: [winSpark], pools: []),
                source: descSpark.source,
                sourceDisplayName: "Spark",
                readAt: now.addingTimeInterval(-1800)
            )
            try recordSample(to: sampleLog, provider: pSpark, snapshot: snapSpark, at: now.addingTimeInterval(-3600))
            try recordSample(to: sampleLog, provider: pSpark, snapshot: snapSpark, at: now.addingTimeInterval(-1800))

            let reader = FileUsageHistoryReader(directory: tempDir)
            let readResult = reader.read(span: span, now: now)
            let state = UsageHistoryBuilder.state(
                read: readResult,
                span: span,
                now: now,
                registered: statusItem.historyInputs().registered,
                known: statusItem.historyInputs().known
            )
            statusItem.selectHistoryWindowProvider(pSpark)
            statusItem.windowHistory.setStateForProbe(state, span: span)
            return (AnyView(HistoryWindowView(model: statusItem, history: statusItem.windowHistory)), statusItem)
        }

        if scenario == "history_window_five_providers" {
            let pD = try! ProviderID(validating: "spark")
            let pE = try! ProviderID(validating: "copilot")
            let poolD = try! QuotaPool(validating: "spark.main")
            let poolE = try! QuotaPool(validating: "copilot.main")
            let descD = try! ReaderDescriptor(
                provider: pD,
                presentation: ProviderPresentation(displayName: "Spark", compactLabel: "SP", accessibilityName: "Spark", corePool: poolD),
                source: try! SourceID(validating: "spark.src"),
                sourceDisplayName: "Spark",
                cost: .free,
                pollInterval: 300,
                minimumInterval: 30
            )
            let descE = try! ReaderDescriptor(
                provider: pE,
                presentation: ProviderPresentation(displayName: "Copilot", compactLabel: "CP", accessibilityName: "Copilot", corePool: poolE),
                source: try! SourceID(validating: "copilot.src"),
                sourceDisplayName: "Copilot",
                cost: .free,
                pollInterval: 300,
                minimumInterval: 30
            )
            let (statusItem, _, _) = makeHarness(
                now: now,
                pinned: [.claude, .codex, .antigravity, pD, pE],
                extraDescriptors: [descD, descE]
            )
            let sampleLog = FileUsageSampleLog(directory: tempDir)
            let t1 = now.addingTimeInterval(-3600)
            let t2 = now.addingTimeInterval(-1800)
            let claudeSnap = makeClaudeSnapshot(now: now, sessionUsed: 30.0, weeklyUsed: 40.0)
            let codexSnap = makeCodexSnapshot(now: now, weeklyUsed: 35.0)
            let agSnap = makeAntigravitySnapshot(now: now, gemini5hUsed: 25.0, geminiWeeklyUsed: 35.0)

            let winD = UsageWindow(id: try! WindowID(validating: "spark.win"), pool: poolD, period: .session, displayLabel: "Session", used: try! Percentage(used: 20), resetsAt: now.addingTimeInterval(3600), length: 5 * 60 * 60)
            let snapD = ProviderSnapshot(provider: pD, reading: ProviderReading(windows: [winD], pools: []), source: descD.source, sourceDisplayName: "Spark", readAt: t1)

            let winE = UsageWindow(id: try! WindowID(validating: "copilot.win"), pool: poolE, period: .weekly, displayLabel: "Weekly", used: try! Percentage(used: 55), resetsAt: now.addingTimeInterval(86400 * 3), length: 7 * 24 * 60 * 60)
            let snapE = ProviderSnapshot(provider: pE, reading: ProviderReading(windows: [winE], pools: []), source: descE.source, sourceDisplayName: "Copilot", readAt: t2)

            for t in [t1, t2] {
                try recordSample(to: sampleLog, provider: .claude, snapshot: claudeSnap, at: t)
                try recordSample(to: sampleLog, provider: .codex, snapshot: codexSnap, at: t)
                try recordSample(to: sampleLog, provider: .antigravity, snapshot: agSnap, at: t)
                try recordSample(to: sampleLog, provider: pD, snapshot: snapD, at: t)
                try recordSample(to: sampleLog, provider: pE, snapshot: snapE, at: t)
            }

            let reader = FileUsageHistoryReader(directory: tempDir)
            let readResult = reader.read(span: span, now: now)
            let state = UsageHistoryBuilder.state(
                read: readResult,
                span: span,
                now: now,
                registered: statusItem.historyInputs().registered,
                known: statusItem.historyInputs().known
            )
            statusItem.selectHistoryWindowProvider(.claude)
            statusItem.windowHistory.setStateForProbe(state, span: span)
            return (AnyView(HistoryWindowView(model: statusItem, history: statusItem.windowHistory)), statusItem)
        }

        if scenario == "history_window_reset" {
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            let sampleLog = FileUsageSampleLog(directory: tempDir)
            let spanDuration: TimeInterval = 86400
            let cadence: TimeInterval = 300
            let sampleCount = Int(spanDuration / cadence)
            let startTime = now.addingTimeInterval(-spanDuration)

            let tReset1 = now.addingTimeInterval(-15 * 3600)
            let tReset2 = now.addingTimeInterval(-7 * 3600)

            for stepIndex in 0...sampleCount {
                let t = startTime.addingTimeInterval(Double(stepIndex) * cadence)
                let sessionReset: Date
                let sessionStart: Date
                if t < tReset1 {
                    sessionReset = tReset1
                    sessionStart = tReset1.addingTimeInterval(-5 * 3600)
                } else if t < tReset2 {
                    sessionReset = tReset2
                    sessionStart = tReset2.addingTimeInterval(-5 * 3600)
                } else {
                    sessionReset = now.addingTimeInterval(3 * 3600)
                    sessionStart = tReset2
                }
                let progress = max(0.0, min(1.0, (t.timeIntervalSince(sessionStart)) / (sessionReset.timeIntervalSince(sessionStart))))
                let sessionUsed = 10.0 + 80.0 * progress
                let weeklyUsed = 45.0

                let snapshot = makeClaudeSnapshot(
                    now: t,
                    sessionUsed: sessionUsed,
                    weeklyUsed: weeklyUsed,
                    readAt: t,
                    sessionResetsAt: sessionReset,
                    weeklyResetsAt: now.addingTimeInterval(86400 * 3)
                )
                try recordSample(to: sampleLog, provider: .claude, snapshot: snapshot, at: t)
            }

            let reader = FileUsageHistoryReader(directory: tempDir)
            let readResult = reader.read(span: span, now: now)
            let state = UsageHistoryBuilder.state(
                read: readResult,
                span: span,
                now: now,
                registered: statusItem.historyInputs().registered,
                known: statusItem.historyInputs().known
            )
            statusItem.selectHistoryWindowProvider(.claude)
            statusItem.windowHistory.setStateForProbe(state, span: span)
            return (AnyView(HistoryWindowView(model: statusItem, history: statusItem.windowHistory)), statusItem)
        }

        if scenario == "history_window_off_stretch" || scenario == "history_window_off_hover" {
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            let dayStart = floor(now.timeIntervalSince1970 / 86400) * 86400
            func utc(daysAgo: Int, hour: Int) -> Date {
                Date(timeIntervalSince1970: dayStart - Double(daysAgo * 86400) + Double(hour * 3600))
            }
            let stretches: [(from: Date, until: Date?)] = scenario == "history_window_off_stretch"
                ? [(from: utc(daysAgo: 6, hour: 9), until: utc(daysAgo: 6, hour: 15)),
                   (from: utc(daysAgo: 3, hour: 10), until: utc(daysAgo: 2, hour: 12)),
                   (from: utc(daysAgo: 0, hour: 10), until: nil)]
                : [(from: utc(daysAgo: 0, hour: 8), until: utc(daysAgo: 0, hour: 10))]
            let sampleLog = FileUsageSampleLog(directory: tempDir)
            try recordCodexAwake(to: sampleLog, from: now.addingTimeInterval(-span.duration), to: now, off: stretches)
            let off = try probeOffStretches(directory: tempDir, provider: .codex, stretches: stretches, span: span, now: now)
            let readResult = FileUsageHistoryReader(directory: tempDir).read(span: span, now: now)
            let state = UsageHistoryBuilder.state(read: readResult, span: span, now: now,
                                                  registered: statusItem.historyInputs().registered,
                                                  known: statusItem.historyInputs().known, offStretches: off)
            statusItem.selectHistoryWindowProvider(.codex)
            statusItem.windowHistory.setStateForProbe(state, span: span)

            var hover: Date?
            if scenario == "history_window_off_hover" {
                let hoverTime = utc(daysAgo: 0, hour: 9)
                guard case .loaded(let h) = state, let codex = h.providers.first(where: { $0.provider == .codex }),
                      HistoryWindowPresentation.offStretch(for: codex, hover: hoverTime) != nil else {
                    fatalError("history_window_off_hover: precondition failed: the hover is not inside an off stretch")
                }
                hover = hoverTime
            }
            return (AnyView(HistoryWindowView(model: statusItem, history: statusItem.windowHistory, initialHover: hover)), statusItem)
        }

        if scenario == "history_window_24h" || scenario == "history_window_hover" {
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            let sampleLog = FileUsageSampleLog(directory: tempDir)
            let spanDuration: TimeInterval = 86400
            let cadence: TimeInterval = 300
            let sampleCount = Int(spanDuration / cadence)
            let startTime = now.addingTimeInterval(-spanDuration)

            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(secondsFromGMT: 0)!

            for stepIndex in 0...sampleCount {
                let t = startTime.addingTimeInterval(Double(stepIndex) * cadence)
                let hour = utc.component(.hour, from: t)
                let minute = utc.component(.minute, from: t)
                guard (7..<19).contains(hour) else { continue }

                if hour == 9 && minute == 0 {
                    try recordSample(to: sampleLog, provider: .claude, outcome: "cancelled", at: t)
                } else if hour == 11 && (minute == 0 || minute == 5 || minute == 10) {
                    try recordSample(to: sampleLog, provider: .claude, outcome: "transport", at: t)
                } else if (8...9).contains(hour) && !(hour == 9 && minute == 0) {
                    let snapshot = makeClaudeSnapshotWeeklyOnly(
                        now: t,
                        weeklyUsed: 52.0,
                        readAt: t,
                        weeklyResetsAt: now.addingTimeInterval(86400 * 3)
                    )
                    try recordSample(to: sampleLog, provider: .claude, snapshot: snapshot, at: t)
                } else {
                    let progress = Double(hour - 7) / 12.0
                    let snapshot = makeClaudeSnapshot(
                        now: t,
                        sessionUsed: 15.0 + 70.0 * progress,
                        weeklyUsed: 50.0 + 10.0 * progress,
                        readAt: t,
                        sessionResetsAt: now.addingTimeInterval(3600),
                        weeklyResetsAt: now.addingTimeInterval(86400 * 3)
                    )
                    try recordSample(to: sampleLog, provider: .claude, snapshot: snapshot, at: t)
                }
            }

            let reader = FileUsageHistoryReader(directory: tempDir)
            let readResult = reader.read(span: span, now: now)
            let state = UsageHistoryBuilder.state(
                read: readResult,
                span: span,
                now: now,
                registered: statusItem.historyInputs().registered,
                known: statusItem.historyInputs().known
            )
            statusItem.selectHistoryWindowProvider(.claude)
            statusItem.windowHistory.setStateForProbe(state, span: span)

            let hover: Date?
            if scenario == "history_window_hover" {
                let hoverTime = now.addingTimeInterval(-1650)
                let tEarlier = now.addingTimeInterval(-1800)
                let tLater = now.addingTimeInterval(-1500)
                guard case .loaded(let h) = state,
                      let provHist = h.providers.first(where: { $0.provider == .claude }) else {
                    fatalError("history_window_hover: could not load Claude provider history")
                }
                guard provHist.events.contains(where: { abs($0.t.timeIntervalSince(tEarlier)) < 1 }),
                      provHist.events.contains(where: { abs($0.t.timeIntervalSince(tLater)) < 1 }) else {
                    fatalError("history_window_hover: precondition failed: readings at \(tEarlier) and \(tLater) not found")
                }
                guard let chosen = HistoryWindowPresentation.readoutEvent(for: provHist, hover: hoverTime),
                      abs(chosen.t.timeIntervalSince(tLater)) < 1 else {
                    fatalError("history_window_hover: precondition failed: readoutEvent did not choose later reading at \(tLater)")
                }
                let iso = ISO8601DateFormatter()
                print("history_window_hover: readings at \(iso.string(from: tEarlier)) and \(iso.string(from: tLater)); hover at \(iso.string(from: hoverTime)) chose later reading at \(iso.string(from: chosen.t))")
                hover = hoverTime
            } else {
                hover = nil
            }
            return (AnyView(HistoryWindowView(model: statusItem, history: statusItem.windowHistory, initialHover: hover)), statusItem)
        }

        if scenario == "history_window_7d" {
            let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
            let sampleLog = FileUsageSampleLog(directory: tempDir)
            let nowEpoch = now.timeIntervalSince1970
            let utcDayStart = floor(nowEpoch / 86400) * 86400

            // Days 6 down to 1: Mark's shape, Mac awake in uneven stretches at 5-minute cadence,
            // weekly value rising, plus exactly two lone readings in the whole week.
            let weeklyReset = now.addingTimeInterval(86400 * 3)

            struct Stretch {
                let daysAgo: Int
                let startSeconds: Int
                let endSeconds: Int
                let sessionStart: Double
                let sessionEnd: Double
                let weeklyStart: Double
                let weeklyEnd: Double
            }

            let stretches: [Stretch] = [
                // Day 6: one stretch 09:00–12:30 (rising 20% -> 23%)
                Stretch(daysAgo: 6, startSeconds: 9 * 3600, endSeconds: Int(12.5 * 3600), sessionStart: 15.0, sessionEnd: 45.0, weeklyStart: 20.0, weeklyEnd: 23.0),
                // Day 5: one stretch 13:00–17:00 (rising 25% -> 28%)
                Stretch(daysAgo: 5, startSeconds: 13 * 3600, endSeconds: 17 * 3600, sessionStart: 20.0, sessionEnd: 60.0, weeklyStart: 25.0, weeklyEnd: 28.0),
                // Day 4: two stretches: 08:30–11:30 (rising 29% -> 31%) and 14:00–18:00 (rising 31% -> 34%)
                Stretch(daysAgo: 4, startSeconds: Int(8.5 * 3600), endSeconds: Int(11.5 * 3600), sessionStart: 15.0, sessionEnd: 50.0, weeklyStart: 29.0, weeklyEnd: 31.0),
                Stretch(daysAgo: 4, startSeconds: 14 * 3600, endSeconds: 18 * 3600, sessionStart: 25.0, sessionEnd: 70.0, weeklyStart: 31.0, weeklyEnd: 34.0),
                // Day 3: one stretch 10:00–16:00 (rising 35% -> 39%)
                Stretch(daysAgo: 3, startSeconds: 10 * 3600, endSeconds: 16 * 3600, sessionStart: 20.0, sessionEnd: 70.0, weeklyStart: 35.0, weeklyEnd: 39.0),
                // Day 2: one stretch 09:00–13:00 (rising 40% -> 43%)
                Stretch(daysAgo: 2, startSeconds: 9 * 3600, endSeconds: 13 * 3600, sessionStart: 20.0, sessionEnd: 60.0, weeklyStart: 40.0, weeklyEnd: 43.0),
                // Day 1: two stretches: 08:00–11:00 (rising 44% -> 46%) and 15:00–18:30 (rising 46% -> 48%)
                Stretch(daysAgo: 1, startSeconds: 8 * 3600, endSeconds: 11 * 3600, sessionStart: 20.0, sessionEnd: 50.0, weeklyStart: 44.0, weeklyEnd: 46.0),
                Stretch(daysAgo: 1, startSeconds: 15 * 3600, endSeconds: Int(18.5 * 3600), sessionStart: 30.0, sessionEnd: 65.0, weeklyStart: 46.0, weeklyEnd: 48.0),
            ]

            for stretch in stretches {
                let duration = Double(stretch.endSeconds - stretch.startSeconds)
                for s in stride(from: stretch.startSeconds, through: stretch.endSeconds, by: 300) {
                    let t = Date(timeIntervalSince1970: utcDayStart - Double(stretch.daysAgo) * 86400 + Double(s))
                    let progress = Double(s - stretch.startSeconds) / duration
                    let sessionUsed = stretch.sessionStart + (stretch.sessionEnd - stretch.sessionStart) * progress
                    let weeklyUsed = stretch.weeklyStart + (stretch.weeklyEnd - stretch.weeklyStart) * progress
                    let snap = makeClaudeSnapshot(now: t, sessionUsed: sessionUsed, weeklyUsed: weeklyUsed, readAt: t, weeklyResetsAt: weeklyReset)
                    try recordSample(to: sampleLog, provider: .claude, snapshot: snap, at: t)
                }
            }

            // Exactly two lone readings in the whole week:
            // Day 5 at 04:00 (weekly 24%)
            let tLone1 = Date(timeIntervalSince1970: utcDayStart - 5 * 86400 + 4 * 3600)
            let snapLone1 = makeClaudeSnapshot(now: tLone1, sessionUsed: 10.0, weeklyUsed: 24.0, readAt: tLone1, weeklyResetsAt: weeklyReset)
            try recordSample(to: sampleLog, provider: .claude, snapshot: snapLone1, at: tLone1)

            // Day 2 at 22:30 (weekly 44%)
            let tLone2 = Date(timeIntervalSince1970: utcDayStart - 2 * 86400 + 22.5 * 3600)
            let snapLone2 = makeClaudeSnapshot(now: tLone2, sessionUsed: 15.0, weeklyUsed: 44.0, readAt: tLone2, weeklyResetsAt: weeklyReset)
            try recordSample(to: sampleLog, provider: .claude, snapshot: snapLone2, at: tLone2)

            // Day 0 (latest day):
            // 1. From 07:00 to 09:00: weekly only reads -> produces .noActiveSession item
            let tDay0Start = Date(timeIntervalSince1970: utcDayStart)
            for m in stride(from: 7 * 3600, through: 9 * 3600, by: 300) {
                let t = tDay0Start.addingTimeInterval(Double(m))
                let snap = makeClaudeSnapshotWeeklyOnly(now: t, weeklyUsed: 48.0, readAt: t, weeklyResetsAt: now.addingTimeInterval(86400 * 3))
                try recordSample(to: sampleLog, provider: .claude, snapshot: snap, at: t)
            }

            // 2. Daytime gap from 09:00 to 11:30 (2.5 hours gap > 45m) -> produces .noReadings item

            // 3. Normal reads from 11:30 to now (now is at 13:00)
            let tNowLimit = Int(now.timeIntervalSince(tDay0Start))
            for m in stride(from: Int(11.5 * 3600), through: tNowLimit, by: 300) {
                let t = tDay0Start.addingTimeInterval(Double(m))
                let snap = makeClaudeSnapshot(now: t, sessionUsed: 40.0, weeklyUsed: 50.0, readAt: t)
                try recordSample(to: sampleLog, provider: .claude, snapshot: snap, at: t)
            }

            let reader = FileUsageHistoryReader(directory: tempDir)
            let readResult = reader.read(span: span, now: now)
            let state = UsageHistoryBuilder.state(
                read: readResult,
                span: span,
                now: now,
                registered: statusItem.historyInputs().registered,
                known: statusItem.historyInputs().known
            )

            guard case .loaded(let h) = state,
                  let provHist = h.providers.first(where: { $0.provider == .claude }) else {
                fatalError("history_window_7d: could not load Claude provider history")
            }
            let rawItems = provHist.explanations
            let sessionItems = rawItems.filter {
                if case .noActiveSession = $0 { return true }
                return false
            }
            let visibleItems = HistoryWindowPresentation.visibleExplanations(for: provHist, span: .week)
            guard !sessionItems.isEmpty && !visibleItems.contains(where: {
                if case .noActiveSession = $0 { return true }
                return false
            }) else {
                fatalError("history_window_7d: precondition failed: sessionItems was empty or visibleItems contained noActiveSession")
            }
            print("history_window_7d: raw \(rawItems.count) items, \(sessionItems.count) session; visible \(visibleItems.count)")

            statusItem.selectHistoryWindowProvider(.claude)
            statusItem.windowHistory.setStateForProbe(state, span: span)
            return (AnyView(HistoryWindowView(model: statusItem, history: statusItem.windowHistory)), statusItem)
        }

        // Standard 30d, recording_since, and worst_case
        let (_, statusItem) = makeThreeProvidersManyPoolsPopover(now: now)
        let sampleLog = FileUsageSampleLog(directory: tempDir)
        let spanDuration: TimeInterval = (scenario == "history_window_recording_since" || scenario == "history_window_worst_case") ? 5 * 86400 : 30 * 86400
        let startTime = now.addingTimeInterval(-spanDuration)
        let cadence: TimeInterval = 300
        let sampleCount = Int(spanDuration / cadence)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!

        for stepIndex in 0...sampleCount {
            let t = startTime.addingTimeInterval(Double(stepIndex) * cadence)
            let hour = utc.component(.hour, from: t)
            guard (7..<19).contains(hour) else { continue }
            let snapshot = makeClaudeSnapshot(now: t, sessionUsed: 35.0, weeklyUsed: 42.0, readAt: t)
            try recordSample(to: sampleLog, provider: .claude, snapshot: snapshot, at: t)
        }

        if scenario == "history_window_worst_case" {
            let todayName = "samples-" + FileUsageSampleLog.dayFormatter.string(from: now) + ".jsonl"
            let fileURL = tempDir.appendingPathComponent(todayName)
            let handle = try FileHandle(forWritingTo: fileURL)
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: Data("{\"corrupt\":true}\n".utf8))
            try handle.close()
        }

        let reader = FileUsageHistoryReader(directory: tempDir)
        let readResult = reader.read(span: span, now: now)
        let state = UsageHistoryBuilder.state(
            read: readResult,
            span: span,
            now: now,
            registered: statusItem.historyInputs().registered,
            known: statusItem.historyInputs().known
        )
        statusItem.selectHistoryWindowProvider(.claude)
        statusItem.windowHistory.setStateForProbe(state, span: span)
        return (AnyView(HistoryWindowView(model: statusItem, history: statusItem.windowHistory)), statusItem)
    }

    // MARK: - Fixture Builders (Driven through real decoders)

    static func makeClaudeSnapshot(
        now: Date,
        sessionUsed: Double,
        weeklyUsed: Double = 50.0,
        readAt: Date? = nil,
        sessionResetsAt: Date? = nil,
        weeklyResetsAt: Date? = nil
    ) -> ProviderSnapshot {
        let iso = ISO8601DateFormatter()
        let resetSession = iso.string(from: sessionResetsAt ?? now.addingTimeInterval(3600))
        let resetWeekly = iso.string(from: weeklyResetsAt ?? now.addingTimeInterval(86400 * 3))
        let payload = """
        {
          "five_hour": {
            "utilization": \(sessionUsed),
            "resets_at": "\(resetSession)"
          },
          "seven_day": {
            "utilization": \(weeklyUsed),
            "resets_at": "\(resetWeekly)"
          }
        }
        """
        let reading = try! ClaudeUsageDecoder.decode(Data(payload.utf8))
        return ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: ClaudeUsageReader.defaultDescriptor.source,
            sourceDisplayName: ClaudeUsageReader.defaultDescriptor.sourceDisplayName,
            readAt: readAt ?? now.addingTimeInterval(-120)
        )
    }

    static func makeClaudeSnapshotWeeklyOnly(
        now: Date,
        weeklyUsed: Double = 50.0,
        readAt: Date? = nil,
        weeklyResetsAt: Date? = nil
    ) -> ProviderSnapshot {
        let iso = ISO8601DateFormatter()
        let resetWeekly = iso.string(from: weeklyResetsAt ?? now.addingTimeInterval(86400 * 3))
        let payload = """
        {
          "seven_day": {
            "utilization": \(weeklyUsed),
            "resets_at": "\(resetWeekly)"
          }
        }
        """
        let reading = try! ClaudeUsageDecoder.decode(Data(payload.utf8))
        return ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: ClaudeUsageReader.defaultDescriptor.source,
            sourceDisplayName: ClaudeUsageReader.defaultDescriptor.sourceDisplayName,
            readAt: readAt ?? now.addingTimeInterval(-120)
        )
    }

    private static func makeAntigravitySnapshot(
        now: Date,
        gemini5hUsed: Double,
        geminiWeeklyUsed: Double = 30.0,
        threeP5hUsed: Double = 0.0,
        threePWeeklyUsed: Double = 0.0,
        readAt: Date? = nil,
        gemini5hResetsAt: Date? = nil,
        geminiWeeklyResetsAt: Date? = nil,
        threeP5hResetsAt: Date? = nil,
        threePWeeklyResetsAt: Date? = nil,
        argonWeeklyUsed: Double? = nil,
        argonWeeklyResetsAt: Date? = nil,
        untouched: Set<String> = [],
        disabled: Set<String> = [],
        weeklyOnly: Bool = false,
        omits3p: Bool = false
    ) -> ProviderSnapshot {
        let iso = ISO8601DateFormatter()
        // Antigravity reported a dated unused window's reset as its last fetch plus the window length, so dated unused
        // windows share one start (FINDING.md, 16 Oct 2026). Invented resets would read as chained windows under the
        // payload idle rule. An explicit reset still wins: that is how a scenario draws a chained window.
        // Since 24 Nov 2026 an untouched bucket carries no resetTime at all. `untouched` names the bucket ids whose key
        // is left out. Each must be at 0% used. The idle rule has no start for them, so they are not comparators.
        // `disabled` names the bucket ids marked `"disabled": true`. The decoder withholds their number.
        func resetAndDisabledParts(_ bucketId: String, _ reset: String) -> String {
            (untouched.contains(bucketId) ? "" : ",\n                    \"resetTime\": \"\(reset)\"")
                + (disabled.contains(bucketId) ? ",\n                    \"disabled\": true" : "")
        }
        let fetchedAt = readAt ?? now.addingTimeInterval(-60)
        func defaultReset(used: Double, inUseOffset: TimeInterval, length: TimeInterval) -> Date {
            used == 0 ? fetchedAt.addingTimeInterval(length) : now.addingTimeInterval(inUseOffset)
        }
        let rGemini5h = iso.string(from: gemini5hResetsAt ?? defaultReset(used: gemini5hUsed, inUseOffset: 7200, length: 5 * 3600))
        let rGeminiWk = iso.string(from: geminiWeeklyResetsAt ?? defaultReset(used: geminiWeeklyUsed, inUseOffset: 86400 * 5, length: 7 * 86400))
        let r3p5h = iso.string(from: threeP5hResetsAt ?? defaultReset(used: threeP5hUsed, inUseOffset: 1800, length: 5 * 3600))
        let r3pWk = iso.string(from: threePWeeklyResetsAt ?? defaultReset(used: threePWeeklyUsed, inUseOffset: 86400 * 2, length: 7 * 86400))

        let fGemini5h = max(0.0, (100.0 - gemini5hUsed) / 100.0)
        let fGeminiWk = max(0.0, (100.0 - geminiWeeklyUsed) / 100.0)
        let f3p5h = max(0.0, (100.0 - threeP5hUsed) / 100.0)
        let f3pWk = max(0.0, (100.0 - threePWeeklyUsed) / 100.0)

        // The third group is the "Gemini 4 Argon" group first seen on 16 Oct 2026. It is present only when asked for,
        // so every earlier scenario still decodes the four-window payload.
        let argonGroup: String
        if let argonWeeklyUsed {
            let rArgonWk = iso.string(from: argonWeeklyResetsAt ?? defaultReset(used: argonWeeklyUsed, inUseOffset: 86400 * 7, length: 7 * 86400))
            let fArgonWk = max(0.0, (100.0 - argonWeeklyUsed) / 100.0)
            argonGroup = """
            ,
              {
                "displayName": "Gemini 4 Argon",
                "description": "Models within this group: Gemini 4 Argon",
                "buckets": [
                  {
                    "bucketId": "gemini-argon-wtu-weekly",
                    "displayName": "Gemini 4 Argon Weekly Limit",
                    "window": "weekly",
                    "remainingFraction": \(fArgonWk),
                    "resetTime": "\(rArgonWk)"
                  }
                ]
              }
            """
        } else {
            argonGroup = ""
        }

        // A plan with weekly limits only sends no 5h bucket in either group. The 5h values are then ignored.
        func fiveHourBucket(_ bucketId: String, fraction: Double, reset: String) -> String {
            guard !weeklyOnly else { return "" }
            return """
            ,
                  {
                    "bucketId": "\(bucketId)",
                    "displayName": "Five Hour Limit Remaining",
                    "window": "5h",
                    "remainingFraction": \(fraction)\(resetAndDisabledParts(bucketId, reset))
                  }
            """
        }

        let threePGroup = omits3p ? "" : """
            ,
              {
                "displayName": "Claude and GPT models",
                "description": "Models within this group: Claude Opus, Claude Sonnet, GPT-OSS",
                "buckets": [
                  {
                    "bucketId": "3p-weekly",
                    "displayName": "Weekly Limit Remaining",
                    "window": "weekly",
                    "remainingFraction": \(f3pWk)\(resetAndDisabledParts("3p-weekly", r3pWk))
                  }\(fiveHourBucket("3p-5h", fraction: f3p5h, reset: r3p5h))
                ]
              }
            """

        let payload = """
        {
          "response": {
            "groups": [
              {
                "displayName": "Gemini Models",
                "description": "Models within this group: Gemini Flash, Gemini Pro",
                "buckets": [
                  {
                    "bucketId": "gemini-weekly",
                    "displayName": "Weekly Limit Remaining",
                    "window": "weekly",
                    "remainingFraction": \(fGeminiWk)\(resetAndDisabledParts("gemini-weekly", rGeminiWk))
                  }\(fiveHourBucket("gemini-5h", fraction: fGemini5h, reset: rGemini5h))
                ]
              }\(threePGroup)\(argonGroup)
            ]
          }
        }
        """
        let reading = try! AntigravityQuotaDecoder.decode(Data(payload.utf8))
        return ProviderSnapshot(
            provider: .antigravity,
            reading: reading,
            source: AntigravityUsageReader.defaultDescriptor.source,
            sourceDisplayName: AntigravityUsageReader.defaultDescriptor.sourceDisplayName,
            readAt: readAt ?? now.addingTimeInterval(-60)
        )
    }

    private static func makeGenericSnapshot(
        provider: ProviderID,
        sessionUsed: Double,
        now: Date
    ) -> ProviderSnapshot {
        let pool = try! QuotaPool(validating: "\(provider.rawValue).pool")
        let window = UsageWindow(
            id: try! WindowID(validating: "\(provider.rawValue).session"),
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try! Percentage(used: sessionUsed),
            resetsAt: now.addingTimeInterval(3600),
            length: 5 * 60 * 60
        )
        let reading = ProviderReading(
            windows: [window],
            pools: [QuotaPoolInfo(pool: pool, displayName: "\(provider.rawValue.capitalized) Pool")]
        )
        return ProviderSnapshot(
            provider: provider,
            reading: reading,
            source: try! SourceID(validating: "\(provider.rawValue).source"),
            sourceDisplayName: "\(provider.rawValue.capitalized) Source",
            readAt: now.addingTimeInterval(-60)
        )
    }

    // Helpers to construct deterministic popovers

    private static func makeTwoPoolsPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude, .antigravity])

        let claudeSnapshot = makeClaudeSnapshot(now: now, sessionUsed: 35.0, weeklyUsed: 50.0, readAt: now.addingTimeInterval(-120))
        let agSnapshot = makeAntigravitySnapshot(
            now: now,
            gemini5hUsed: 15.0,
            geminiWeeklyUsed: 30.0,
            threeP5hUsed: 72.0,
            threePWeeklyUsed: 80.0,
            readAt: now.addingTimeInterval(-60)
        )

        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: claudeSnapshot, status: .live),
            .antigravity: ProviderState(lastGood: agSnapshot, status: .live)
        ])

        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeNoLiveSnapshotPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.antigravity])
        statusItem.updateUI(states: [
            .antigravity: ProviderState(lastGood: nil, status: .unavailable(.providerNotRunning))
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeRateLimitedPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude])
        let resetsAt = now.addingTimeInterval(3600)
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: nil, status: .rateLimited(until: resetsAt))
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeReadingExpiredPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude])
        let expiredSnapshot = makeClaudeSnapshot(
            now: now,
            sessionUsed: 35.0,
            weeklyUsed: 50.0,
            readAt: now.addingTimeInterval(-2000)
        )
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: expiredSnapshot, status: .live)
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeClaudeSnapshotWithLapsedSession(
        now: Date,
        weeklyUsed: Double = 50.0,
        readAt: Date? = nil
    ) -> ProviderSnapshot {
        let iso = ISO8601DateFormatter()
        let resetWeekly = iso.string(from: now.addingTimeInterval(86400 * 3))
        let payload = """
        {
          "five_hour": {
            "utilization": 0.0,
            "resets_at": null
          },
          "seven_day": {
            "utilization": \(weeklyUsed),
            "resets_at": "\(resetWeekly)"
          }
        }
        """
        let reading = try! ClaudeUsageDecoder.decode(Data(payload.utf8))
        return ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: ClaudeUsageReader.defaultDescriptor.source,
            sourceDisplayName: ClaudeUsageReader.defaultDescriptor.sourceDisplayName,
            readAt: readAt ?? now.addingTimeInterval(-120)
        )
    }

    private static func makeLapsedSessionPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude])
        let claudeSnapshot = makeClaudeSnapshotWithLapsedSession(
            now: now,
            weeklyUsed: 50.0,
            readAt: now.addingTimeInterval(-120)
        )
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: claudeSnapshot, status: .live)
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeIdleRollingPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.antigravity])
        let agSnapshot = makeAntigravitySnapshot(
            now: now,
            gemini5hUsed: 15.0,
            geminiWeeklyUsed: 30.0,
            threeP5hUsed: 0.0,
            threePWeeklyUsed: 0.0,
            readAt: now.addingTimeInterval(-60)
        )
        statusItem.updateUI(states: [
            .antigravity: ProviderState(lastGood: agSnapshot, status: .live)
        ])
        statusItem.togglePoolExpanded(provider: .antigravity, pool: try! QuotaPool(validating: "3p"))
        statusItem.toggleResetTimesExpanded(provider: .antigravity)
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    /// Antigravity alone, with the "Gemini 4 Argon" group (first seen 16 Oct 2026). Internal rather than private so
    /// that a test can read the popover it builds.
    static func makeAntigravityArgonPopover(
        now: Date,
        gemini5hUsed: Double,
        geminiWeeklyUsed: Double,
        threeP5hUsed: Double,
        threePWeeklyUsed: Double,
        argonWeeklyUsed: Double,
        expandedPools: [String],
        expandsDetails: Bool
    ) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.antigravity], onlyPinnedReaders: true)
        let agSnapshot = makeAntigravitySnapshot(
            now: now,
            gemini5hUsed: gemini5hUsed,
            geminiWeeklyUsed: geminiWeeklyUsed,
            threeP5hUsed: threeP5hUsed,
            threePWeeklyUsed: threePWeeklyUsed,
            readAt: now.addingTimeInterval(-60),
            argonWeeklyUsed: argonWeeklyUsed
        )
        statusItem.updateUI(states: [
            .antigravity: ProviderState(lastGood: agSnapshot, status: .live)
        ])
        for pool in expandedPools {
            statusItem.togglePoolExpanded(provider: .antigravity, pool: try! QuotaPool(validating: pool))
        }
        if expandsDetails {
            statusItem.toggleResetTimesExpanded(provider: .antigravity)
        }
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    /// Antigravity alone, from the 25 Nov 2026 capture (`Tests/Fixtures/antigravity-quota-summary-untouched-3p.json`)
    /// moved to the probe's clock: no Argon group, both "Claude and GPT models" limits untouched with no reset, Gemini
    /// weekly 18.056124% used and refilling in 5 days 21 hours, Gemini 5h unused and dated. The 3p pool is expanded.
    /// Internal so a test can read the popover it builds.
    static func makeAntigravityUntouched3pPopover(
        now: Date,
        expandsDetails: Bool
    ) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.antigravity], onlyPinnedReaders: true)
        let agSnapshot = makeAntigravitySnapshot(
            now: now,
            gemini5hUsed: 0,
            geminiWeeklyUsed: 18.056124,
            readAt: now.addingTimeInterval(-60),
            geminiWeeklyResetsAt: now.addingTimeInterval(5 * 86400 + 21 * 3600),
            untouched: ["3p-5h", "3p-weekly"]
        )
        statusItem.updateUI(states: [
            .antigravity: ProviderState(lastGood: agSnapshot, status: .live)
        ])
        statusItem.togglePoolExpanded(provider: .antigravity, pool: try! QuotaPool(validating: "3p"))
        if expandsDetails {
            statusItem.toggleResetTimesExpanded(provider: .antigravity)
        }
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    /// The Gemini weekly bucket in `makeAntigravityWeeklyOnlyPopover`: 35% used, or 0% with no reset, or 0% with one.
    enum WeeklyOnlyGemini { case used, untouched, unusedWithReset }

    /// Antigravity alone on a plan with weekly limits only, so no 5h bucket. `includes3p` false is the free plan,
    /// with no "Claude and GPT models" group. True is the shape reported for Google AI Plus, with that
    /// group's weekly limit untouched and its pool expanded. The values are invented. Internal so a test can read the popover it builds.
    static func makeAntigravityWeeklyOnlyPopover(
        now: Date,
        includes3p: Bool,
        expandsDetails: Bool,
        gemini: WeeklyOnlyGemini = .used
    ) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.antigravity], onlyPinnedReaders: true)
        let agSnapshot = makeAntigravitySnapshot(
            now: now,
            gemini5hUsed: 0,
            geminiWeeklyUsed: gemini == .used ? 35 : 0,
            readAt: now.addingTimeInterval(-60),
            untouched: gemini == .untouched ? ["gemini-weekly", "3p-weekly"] : ["3p-weekly"],
            weeklyOnly: true,
            omits3p: !includes3p
        )
        statusItem.updateUI(states: [
            .antigravity: ProviderState(lastGood: agSnapshot, status: .live)
        ])
        if includes3p {
            statusItem.togglePoolExpanded(provider: .antigravity, pool: try! QuotaPool(validating: "3p"))
        }
        if expandsDetails {
            statusItem.toggleResetTimesExpanded(provider: .antigravity)
        }
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    /// Which limit `makeAntigravityWithheldPopover` marks as disabled.
    enum WithheldLimit { case gemini5hBlocked, threeP5hBlocked, geminiWeeklyUnavailable }

    /// Antigravity alone with one limit marked `disabled`. The values are invented: no reply with a disabled limit has been
    /// captured. The "Claude / GPT models" pool is open when its own limit is the one marked. Internal so a test can read
    /// the popover it builds.
    static func makeAntigravityWithheldPopover(
        now: Date,
        limit: WithheldLimit
    ) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.antigravity], onlyPinnedReaders: true)
        let disabled: String
        switch limit {
        case .gemini5hBlocked: disabled = "gemini-5h"
        case .threeP5hBlocked: disabled = "3p-5h"
        case .geminiWeeklyUnavailable: disabled = "gemini-weekly"
        }
        let agSnapshot = makeAntigravitySnapshot(
            now: now,
            gemini5hUsed: 40,
            geminiWeeklyUsed: limit == .gemini5hBlocked ? 100 : 30,
            threeP5hUsed: 20,
            threePWeeklyUsed: limit == .threeP5hBlocked ? 100 : 10,
            readAt: now.addingTimeInterval(-60),
            disabled: [disabled]
        )
        statusItem.updateUI(states: [
            .antigravity: ProviderState(lastGood: agSnapshot, status: .live)
        ])
        if limit == .threeP5hBlocked {
            statusItem.togglePoolExpanded(provider: .antigravity, pool: try! QuotaPool(validating: "3p"))
        }
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    /// Antigravity alone, from the history read at 2026-10-11T22:51:44Z moved to the probe's clock. The 3p weekly
    /// window is chained to its 11 Oct boundary. Gemini 5h and 3p 5h are unused and rolling. Internal so a test can
    /// read the popover it builds.
    static func makeAntigravityChainedBesideRollingPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.antigravity], onlyPinnedReaders: true)
        let fetchedAt = now.addingTimeInterval(-60)
        let agSnapshot = makeAntigravitySnapshot(
            now: now,
            gemini5hUsed: 0,
            geminiWeeklyUsed: 40.32683,
            threeP5hUsed: 0,
            threePWeeklyUsed: 0,
            readAt: fetchedAt,
            // In the history row the Gemini weekly reset is 2 d 3 h 53 min 39 s after the fetch.
            geminiWeeklyResetsAt: fetchedAt.addingTimeInterval(186_819),
            // The chained start is its old boundary, 9 h 1 min 44 s before the fetch, as in the history row.
            threePWeeklyResetsAt: fetchedAt.addingTimeInterval(7 * 86_400 - 32_504)
        )
        statusItem.updateUI(states: [
            .antigravity: ProviderState(lastGood: agSnapshot, status: .live)
        ])
        statusItem.togglePoolExpanded(provider: .antigravity, pool: try! QuotaPool(validating: "3p"))
        statusItem.toggleResetTimesExpanded(provider: .antigravity)
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeAuthoriseAccessPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude])
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: nil, status: .unavailable(.authorizationNeededNotAsked))
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeClaudeHelperMissingPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude])
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: nil, status: .unavailable(.providerBinaryMissing))
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeClaudeHelperSpawnFailedPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude])
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: nil, status: .unavailable(.providerSpawnFailed("spawn failed with errno 13")))
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeClaudeCredentialUnreadablePopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude])
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: nil, status: .unavailable(.credentialUnreadable))
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeClaudeAccessDeniedPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude])
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: nil, status: .unavailable(.authorizationDeclined))
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeClaudeCloudflareChallengePopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude])
        let token = "claude_desktop_organizations_cloudflare_challenge"
        statusItem.updateUI(states: [
            .claude: ProviderState(status: .failed(token), lastCompleted: now,
                                   lastFailure: ProviderFailureRecord(at: now, cause: .transport, detail: token))
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeLegacyUnknownPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.antigravity])
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        iso.timeZone = TimeZone(secondsFromGMT: 0)
        let readAtStr = iso.string(from: now.addingTimeInterval(-120))
        let reset5hStr = iso.string(from: now.addingTimeInterval(7200))
        let resetWkStr = iso.string(from: now.addingTimeInterval(86400 * 5))
        let json = """
        {
          "provider": "antigravity",
          "source": "antigravity.local.quota-summary",
          "sourceDisplayName": "Antigravity Language Server",
          "readAt": "\(readAtStr)",
          "windows": [
            {
              "id": "antigravity.gemini-5h",
              "pool": "gemini",
              "period": "session",
              "displayLabel": "5h",
              "used": 15.0,
              "resetsAt": "\(reset5hStr)"
            },
            {
              "id": "antigravity.gemini-weekly",
              "pool": "gemini",
              "period": "weekly",
              "displayLabel": "Weekly",
              "used": 30.0,
              "resetsAt": "\(resetWkStr)"
            }
          ],
          "pools": [
            {
              "pool": "gemini",
              "displayName": "Gemini Models"
            }
          ]
        }
        """
        let snapshot = try! CacheCoding.decoder().decode(ProviderSnapshot.self, from: Data(json.utf8))
        statusItem.updateUI(states: [
            .antigravity: ProviderState(lastGood: snapshot, status: .live)
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    /// Mark's 7 Oct 2026 Wi-Fi-off screenshot, in production's shape. Claude and Codex keep their reading on failure;
    /// Antigravity withdraws it, so its state is built the way the coordinator reaches it: a good read, then
    /// `lastGood = nil` on the failure. Its card must still say when the last good read was.
    static func antigravityFailedAfterReadState(now: Date) -> ProviderState {
        // The fields the coordinator sets on that failure (`UsageCoordinator.swift:217`, `:253-254`, `:313-317`), so
        // Settings shows its hint, "Next check" and "Details" rows as the app does (Fable code review P3-1).
        let failedAt = now.addingTimeInterval(-15)
        let detail = "Antigravity quota request returned HTTP 500"
        var state = ProviderState(
            lastGood: makeAntigravitySnapshot(now: now, gemini5hUsed: 20.0, readAt: now.addingTimeInterval(-30)),
            status: .failed(detail),
            nextAttemptAt: now.addingTimeInterval(420),
            lastAttempt: failedAt,
            lastCompleted: failedAt,
            lastFailure: ProviderFailureRecord(at: failedAt, cause: .transport, detail: detail)
        )
        state.lastGood = nil
        return state
    }

    /// The withdrawal above, then a refresh whose read was cancelled: status idle, `lastGood` nil, `lastSuccess` set.
    static func antigravityWithdrawnIdleState(now: Date) -> ProviderState {
        var state = antigravityFailedAfterReadState(now: now)
        state.status = .idle
        return state
    }

    private static func makeAntigravityFailedAfterReadPopover(
        now: Date,
        antigravity: ProviderState? = nil
    ) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude, .codex, .antigravity])
        let offline = ProviderStatus.failed("Network request failed: offline (-1009)")
        statusItem.updateUI(states: [
            .claude: ProviderState(
                lastGood: makeClaudeSnapshot(now: now, sessionUsed: 42.0, readAt: now.addingTimeInterval(-60)),
                status: offline
            ),
            .codex: ProviderState(lastGood: makeCodexSnapshot(now: now, readAt: now.addingTimeInterval(-60)), status: offline),
            .antigravity: antigravity ?? antigravityFailedAfterReadState(now: now)
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeStaleDiagnosticPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.antigravity])
        let staleSnapshot = makeAntigravitySnapshot(
            now: now,
            gemini5hUsed: 20.0,
            geminiWeeklyUsed: 30.0,
            readAt: now.addingTimeInterval(-2700) // 45m ago (>1800s stale)
        )
        statusItem.updateUI(states: [
            .antigravity: ProviderState(lastGood: staleSnapshot, status: .unavailable(.providerNotRunning))
        ])
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeResettingPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.antigravity])

        let agSnapshot = makeAntigravitySnapshot(
            now: now,
            gemini5hUsed: 94.2,
            geminiWeeklyUsed: 8.4,
            threeP5hUsed: 0.0,
            threePWeeklyUsed: 0.0,
            readAt: now.addingTimeInterval(-60),
            gemini5hResetsAt: now.addingTimeInterval(-60)
        )

        statusItem.updateUI(states: [
            .antigravity: ProviderState(lastGood: agSnapshot, status: .live)
        ])

        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeResettingWeekPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.codex])

        let codexSnapshot = makeCodexSnapshot(
            now: now,
            weeklyUsed: 92.0,
            readAt: now.addingTimeInterval(-60),
            weeklyResetsAt: now.addingTimeInterval(-60)
        )

        statusItem.updateUI(states: [
            .codex: ProviderState(lastGood: codexSnapshot, status: .live)
        ])

        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeResettingSideOnlyPopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.antigravity])

        let pool = try! QuotaPool(validating: "3p")
        let window = UsageWindow(
            id: try! WindowID(validating: "antigravity.3p-session"),
            pool: pool,
            period: .session,
            displayLabel: "5h",
            used: try! Percentage(used: 50.0),
            resetsAt: now.addingTimeInterval(-60),
            semantics: .fixedBoundary,
            length: 5 * 60 * 60
        )
        let snapshot = ProviderSnapshot(
            provider: .antigravity,
            reading: ProviderReading(windows: [window], pools: [QuotaPoolInfo(pool: pool, displayName: "3P")]),
            source: AntigravityUsageReader.defaultDescriptor.source,
            sourceDisplayName: AntigravityUsageReader.defaultDescriptor.sourceDisplayName,
            readAt: now.addingTimeInterval(-60)
        )

        statusItem.updateUI(states: [
            .antigravity: ProviderState(lastGood: snapshot, status: .live)
        ])

        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    private static func makeClaudeFablePopover(now: Date) -> (SingleProviderPopoverView, CoordinatorStatusItem) {
        let (statusItem, _, _) = makeHarness(now: now, pinned: [.claude])
        let claudeSnapshot = makeClaudeFableSnapshot(now: now)
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: claudeSnapshot, status: .live)
        ])
        if let fablePool = claudeSnapshot.pools.first(where: { $0.pool != ClaudeUsageDecoder.subscriptionPool.pool }) {
            statusItem.togglePoolExpanded(provider: .claude, pool: fablePool.pool)
        }
        return (SingleProviderPopoverView(model: statusItem), statusItem)
    }

    public static func makeClaudeFableSnapshot(
        now: Date,
        sessionUsed: Double = 38.0,
        weeklyUsed: Double = 26.0,
        fableUsed: Double = 31.0,
        readAt: Date? = nil
    ) -> ProviderSnapshot {
        let iso = ISO8601DateFormatter()
        let resetSession = iso.string(from: now.addingTimeInterval(3600))
        let resetWeekly = iso.string(from: now.addingTimeInterval(86400 * 3))
        let payload = """
        {
          "five_hour": {
            "utilization": \(sessionUsed),
            "resets_at": "\(resetSession)"
          },
          "seven_day": {
            "utilization": \(weeklyUsed),
            "resets_at": "\(resetWeekly)"
          },
          "limits": [
            {
              "kind": "weekly_scoped",
              "group": "weekly",
              "resets_at": "\(resetWeekly)",
              "percent": \(fableUsed),
              "scope": {
                "model": {
                  "display_name": "Fable"
                }
              }
            }
          ]
        }
        """
        let reading = try! ClaudeUsageDecoder.decode(Data(payload.utf8))
        return ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: ClaudeUsageReader.defaultDescriptor.source,
            sourceDisplayName: ClaudeUsageReader.defaultDescriptor.sourceDisplayName,
            readAt: readAt ?? now.addingTimeInterval(-120)
        )
    }

    private static func makeClaudeDesktopSnapshot(now: Date, readAt: Date? = nil) -> ProviderSnapshot {
        let iso = ISO8601DateFormatter()
        let resetSession = iso.string(from: now.addingTimeInterval(3600))
        let resetWeekly = iso.string(from: now.addingTimeInterval(86400 * 3))
        let payload = """
        {
          "five_hour": {
            "utilization": 24.0,
            "resets_at": "\(resetSession)"
          },
          "seven_day": {
            "utilization": 52.0,
            "resets_at": "\(resetWeekly)"
          }
        }
        """
        let reading = try! ClaudeUsageDecoder.decode(Data(payload.utf8))
        return ProviderSnapshot(
            provider: .claude,
            reading: reading,
            source: ClaudeDesktopUsageReader.defaultDescriptor.source,
            sourceDisplayName: ClaudeDesktopUsageReader.defaultDescriptor.sourceDisplayName,
            readAt: readAt ?? now.addingTimeInterval(-120)
        )
    }

    private static func makeRegistry(
        pinned: [ProviderID],
        claudeDescriptor: ReaderDescriptor = ClaudeUsageReader.defaultDescriptor,
        extraDescriptors: [ReaderDescriptor] = [],
        onlyPinnedReaders: Bool = false
    ) -> ProviderRegistry {
        var readers: [any UsageReader] = [
            ProbeFakeReader(descriptor: claudeDescriptor),
            ProbeFakeReader(descriptor: AntigravityUsageReader.defaultDescriptor),
            ProbeFakeReader(descriptor: CodexUsageReader.defaultDescriptor)
        ]
        // The default is all three readers, so a scenario pinned to one provider still draws three cards. A scenario
        // that must show one provider alone asks for only the readers it pins.
        if onlyPinnedReaders {
            readers = readers.filter { pinned.contains($0.descriptor.provider) }
        }
        for desc in extraDescriptors {
            readers.append(ProbeFakeReader(descriptor: desc))
        }
        for p in pinned where p != .claude && p != .antigravity && p != .codex && !extraDescriptors.contains(where: { $0.provider == p }) {
            let desc = try! ReaderDescriptor(
                provider: p,
                presentation: ProviderPresentation(displayName: p.rawValue.capitalized, compactLabel: p.rawValue.capitalized, accessibilityName: p.rawValue.capitalized, corePool: nil),
                source: try! SourceID(validating: "\(p.rawValue).mock"),
                sourceDisplayName: "\(p.rawValue.capitalized) Mock",
                cost: .free,
                pollInterval: 300,
                minimumInterval: 30
            )
            readers.append(ProbeFakeReader(descriptor: desc))
        }

        return try! ProviderRegistry(readers: readers, pinned: pinned)
    }

    static func makeHarness(
        now: Date,
        pinned: [ProviderID],
        claudeDescriptor: ReaderDescriptor = ClaudeUsageReader.defaultDescriptor,
        extraDescriptors: [ReaderDescriptor] = [],
        userDefaults: UserDefaults? = nil,
        loginItem: LoginItemControl? = nil,
        diagnostics: (any RuntimeDiagnostics)? = nil,
        loginItemFirstLaunchError: String? = nil,
        onlyPinnedReaders: Bool = false
    ) -> (CoordinatorStatusItem, ProviderRegistry, FakeWallClock) {
        let clock = FakeWallClock(now: now)
        let registry = makeRegistry(
            pinned: pinned,
            claudeDescriptor: claudeDescriptor,
            extraDescriptors: extraDescriptors,
            onlyPinnedReaders: onlyPinnedReaders
        )
        let coordinator = try! UsageCoordinator(
            registry: registry,
            stateStore: InMemoryProviderStateStore(),
            snapshotStore: InMemoryProviderSnapshotStore(),
            wallClock: clock,
            sleeper: SystemSleeper(),
            diagnostics: RecordingDiagnostics()
        )
        let statusItem = CoordinatorStatusItem(
            coordinator: coordinator,
            registry: registry,
            clock: clock,
            notificationCenter: NotificationCenter(),
            userDefaults: userDefaults,
            loginItem: loginItem,
            diagnostics: diagnostics,
            loginItemFirstLaunchError: loginItemFirstLaunchError,
            createStatusItem: false,
            startTimer: false,
            startObservation: false
        )
        return (statusItem, registry, clock)
    }
}

private struct ProbeFakeReader: UsageReader, @unchecked Sendable {
    let descriptor: ReaderDescriptor
    func read(intent: Intent = .scheduled) async throws -> ProviderReading {
        throw ReadFailure.unavailable(.endpointNotFound)
    }
}

final class FakeWallClock: WallClock, @unchecked Sendable {
    var now: Date
    init(now: Date) { self.now = now }
    func advance(by seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}
