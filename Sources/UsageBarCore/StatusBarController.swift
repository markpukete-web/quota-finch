import AppKit
import Combine
import SwiftUI

public final class StatusBarController {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let model = UsageModel.live()

    private var timer: Timer?
    private var cancellables = Set<AnyCancellable>()

    public init() {
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: PopoverView(model: model))

        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(togglePopover)
        }

        model.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in self?.render(state) }
            .store(in: &cancellables)

        model.refresh()
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.model.refresh()
            // Re-render even when the refresh no-ops, so the staleness fade below
            // still arrives on time.
            self.render(self.model.state)
        }
    }

    /// Five minutes. The endpoint's own Retry-After came back at 196 seconds when
    /// this polled every 60, and these windows move far too slowly to be worth
    /// spending that budget on.
    private static let pollInterval: TimeInterval = 300

    /// Past this, a cached reading stops being "slightly stale" and becomes a
    /// number we can't stand behind.
    private static let staleAfter: TimeInterval = 1800

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            model.refresh()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func render(_ state: UsageState) {
        guard let button = statusItem.button else { return }

        // Only the states you have to act on take the menu bar away from the
        // numbers. A rate limit or a dropped request resolves itself, and
        // discarding a good reading to show an error glyph is strictly worse than
        // showing the reading — these windows barely move minute to minute.
        if state.demandsAttention {
            switch state {
            case .noCredentials:
                button.image = Self.symbol("key.slash", tint: .systemOrange)
                button.title = ""
            default:
                button.image = Self.symbol("exclamationmark.triangle", tint: .systemOrange)
                button.title = " auth"
            }
            return
        }

        guard let snapshot = model.latest else {
            button.image = nil
            button.title = "···"
            return
        }

        let image = Self.barsImage(snapshot.usage)
        let stale = Date().timeIntervalSince(snapshot.at) > Self.staleAfter
        button.image = stale ? Self.faded(image) : image

        if let headline = snapshot.usage.headline {
            button.title = " \(headline.label) \(Int(headline.window.utilisation.rounded()))%"
        } else {
            button.title = ""
        }
    }

    private static func faded(_ image: NSImage) -> NSImage {
        let output = NSImage(size: image.size)
        output.lockFocus()
        image.draw(
            in: NSRect(origin: .zero, size: image.size),
            from: .zero,
            operation: .sourceOver,
            fraction: 0.35
        )
        output.unlockFocus()
        output.isTemplate = false
        return output
    }

    /// Two upright bars — 5-hour on the left, weekly on the right — each drawn to
    /// its own height and coloured by its own severity. Reading both at a glance
    /// is the whole point of the thing living up here.
    static func barsImage(_ usage: Usage) -> NSImage {
        let barWidth: CGFloat = 3
        let gap: CGFloat = 2
        let height: CGFloat = 12

        // Only the windows we actually have get a bar. Drawing an empty track for
        // an absent window makes "no reading" look exactly like "zero percent",
        // and those are different claims.
        let windows = [usage.fiveHour, usage.sevenDay].compactMap { $0 }
        guard !windows.isEmpty else { return NSImage(size: NSSize(width: 1, height: height)) }

        let width = barWidth * CGFloat(windows.count) + gap * CGFloat(windows.count - 1)
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()

        for (index, window) in windows.enumerated() {
            let x = CGFloat(index) * (barWidth + gap)

            let track = NSRect(x: x, y: 0, width: barWidth, height: height)
            NSColor.secondaryLabelColor.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5).fill()

            let clamped = max(0, min(100, window.utilisation))
            let filled = max(2, height * clamped / 100)
            Severity.of(clamped).nsColor.setFill()
            NSBezierPath(
                roundedRect: NSRect(x: x, y: 0, width: barWidth, height: filled),
                xRadius: 1.5,
                yRadius: 1.5
            ).fill()
        }

        image.unlockFocus()
        image.isTemplate = false
        return image
    }

    private static func symbol(_ name: String, tint: NSColor) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: name)
        let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
            .applying(.init(paletteColors: [tint]))
        return image?.withSymbolConfiguration(configuration)
    }
}
