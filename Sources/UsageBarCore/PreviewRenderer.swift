import AppKit

/// Renders the menu bar glyph across a spread of readings and writes a PNG sheet.
///
/// This exists so the bar can be judged without a screenshot — it calls the same
/// `StatusBarController.barsImage` the live agent calls, so what you see here is
/// what sits in the menu bar, not a reimplementation of it.
///
///     claude-usage-bar --render-preview /tmp/preview.png
public enum PreviewRenderer {
    private static let cases: [(String, Double?, Double?)] = [
        ("live now", 2, 65),
        ("earlier today", 15, 63),
        ("5h hot", 63, 41),
        ("both hot", 85, 92),
        ("fresh window", 0, 4),
        ("weekly only", nil, 71),
    ]

    public static func run(path: String) {
        let scale: CGFloat = 8
        let rowHeight: CGFloat = 120
        let width: CGFloat = 520
        let height = rowHeight * CGFloat(cases.count) + 24

        let sheet = NSImage(size: NSSize(width: width, height: height))
        sheet.lockFocus()

        NSColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1).setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()

        for (index, entry) in cases.enumerated() {
            let (label, fiveHour, sevenDay) = entry
            let usage = Usage(
                fiveHour: fiveHour.map { UsageWindow(utilisation: $0, resetsAt: nil) },
                sevenDay: sevenDay.map { UsageWindow(utilisation: $0, resetsAt: nil) },
                plan: "pro"
            )

            let y = height - CGFloat(index + 1) * rowHeight
            let glyph = StatusBarController.barsImage(usage)
            let target = NSRect(
                x: 24,
                y: y + (rowHeight - glyph.size.height * scale) / 2,
                width: glyph.size.width * scale,
                height: glyph.size.height * scale
            )

            NSGraphicsContext.current?.imageInterpolation = .none
            glyph.draw(in: target)

            let headline = usage.headline.map { "\($0.label) \(Int($0.window.utilisation.rounded()))%" } ?? "—"
            let inputs = "5h \(fiveHour.map { "\(Int($0))%" } ?? "n/a")   ·   7d \(sevenDay.map { "\(Int($0))%" } ?? "n/a")"

            draw(headline, at: NSPoint(x: 150, y: y + rowHeight / 2 - 4), size: 22, colour: .white)
            draw(label, at: NSPoint(x: 300, y: y + rowHeight / 2 + 6), size: 13, colour: NSColor.white.withAlphaComponent(0.55))
            draw(inputs, at: NSPoint(x: 300, y: y + rowHeight / 2 - 16), size: 13, colour: NSColor.white.withAlphaComponent(0.4))
        }

        sheet.unlockFocus()

        guard
            let tiff = sheet.tiffRepresentation,
            let bitmap = NSBitmapImageRep(data: tiff),
            let png = bitmap.representation(using: .png, properties: [:])
        else {
            FileHandle.standardError.write(Data("preview: could not encode PNG\n".utf8))
            return
        }

        do {
            try png.write(to: URL(fileURLWithPath: path))
            print("wrote \(path)")
        } catch {
            FileHandle.standardError.write(Data("preview: \(error.localizedDescription)\n".utf8))
        }
    }

    private static func draw(_ text: String, at point: NSPoint, size: CGFloat, colour: NSColor) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular),
            .foregroundColor: colour,
        ]
        NSAttributedString(string: text, attributes: attributes).draw(at: point)
    }
}
