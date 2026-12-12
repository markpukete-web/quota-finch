import AppKit
import XCTest
@testable import UsageBarRuntime

final class IconRendererTests: XCTestCase {
    /// Pins the glyph to the Quill A trace (21 Nov 2026). Today's finch faces right and is solid where
    /// Quill A has its breast band, so a revert to the old path fails the last two groups.
    func testFinchPathIsTheQuillTrace() {
        let path = IconRenderer.finchPath(in: NSRect(x: 0, y: 0, width: 18, height: 18))
        XCTAssertEqual(path.windingRule, .evenOdd)
        XCTAssertEqual(path.bounds.minX, 0.80, accuracy: 0.01)
        XCTAssertEqual(path.bounds.width, 16.40, accuracy: 0.01)
        XCTAssertEqual(path.bounds.minY, 2.62, accuracy: 0.01)
        XCTAssertEqual(path.bounds.height, 12.76, accuracy: 0.01)
        for filled in [NSPoint(x: 9.0, y: 7.0), NSPoint(x: 2.0, y: 7.75), NSPoint(x: 4.0, y: 12.9), NSPoint(x: 2.0, y: 12.4)] {
            XCTAssertTrue(path.contains(filled), "expected ink at \(filled)")
        }
        for empty in [NSPoint(x: 3.5, y: 7.75), NSPoint(x: 15.0, y: 15.0)] {
            XCTAssertFalse(path.contains(empty), "expected no ink at \(empty)")
        }
    }

    // MARK: - Icon attention, plan 2026-12-12 Task 4

    /// Alpha of each pixel at 2x, row 0 at the top.
    private func alphaPixels(_ image: NSImage) throws -> [[UInt8]] {
        let side = 36
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = NSSize(width: 18, height: 18)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
        NSGraphicsContext.restoreGraphicsState()
        return (0..<side).map { y in (0..<side).map { x in UInt8(rep.colorAt(x: x, y: y)!.alphaComponent * 255) } }
    }

    /// Whether the 2x pixel's centre lies within `radius` of the badge's centre.
    private func nearBadge(x: Int, y: Int, radius: CGFloat) -> Bool {
        let px = (CGFloat(x) + 0.5) / 2, py = 18 - (CGFloat(y) + 0.5) / 2
        let dx = px - IconRenderer.badgeCentre.x, dy = py - IconRenderer.badgeCentre.y
        return (dx * dx + dy * dy).squareRoot() <= radius
    }

    /// The badge is laid over today's template finch with no cut-out. That is right only while the glyph leaves the
    /// badge's place empty, with a clear ring around it so the bar's tint never touches the badge. A new glyph with
    /// ink there must bring the cut-out back (12 Dec 2026: the plan's cut-out was measured to remove no ink).
    func testFinchLeavesTheBadgePlaceEmpty() throws {
        let pixels = try alphaPixels(IconRenderer.finchTemplateImage())
        for y in 0..<36 {
            for x in 0..<36 where nearBadge(x: x, y: y, radius: IconRenderer.badgeClearRadius) {
                XCTAssertEqual(pixels[y][x], 0, "finch ink under the badge at \(x),\(y)")
            }
        }
    }

    func testBadgeImagesAreColouredAndSitInTheBadgePlace() throws {
        for badge in [IconRenderer.Badge.low, .exhausted] {
            let image = IconRenderer.badgeImage(badge)
            XCTAssertFalse(image.isTemplate, "\(badge)")
            XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
            let pixels = try alphaPixels(image)
            var inked = 0
            for y in 0..<36 {
                for x in 0..<36 where pixels[y][x] > 0 {
                    inked += 1
                    XCTAssertTrue(
                        nearBadge(x: x, y: y, radius: IconRenderer.badgeDiameter / 2 + 0.5),
                        "badge ink outside its place at \(x),\(y) for \(badge)"
                    )
                }
            }
            XCTAssertGreaterThan(inked, 100, "\(badge) drew too little: the symbol may be missing")
        }
    }

    /// The reference images in the status item tests come from the same renderer, so they cannot see Low drawn as
    /// Exhausted. This pins each badge's own colour and shows the two symbols differ (Codex stage review C7).
    func testLowIsOrangeAndExhaustedIsRedWithDifferentSymbols() throws {
        // At 8x, so the white symbol has a clean outline to measure.
        let side = 144
        func render(_ badge: IconRenderer.Badge) throws -> NSBitmapImageRep {
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            rep.size = NSSize(width: 18, height: 18)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            IconRenderer.badgeImage(badge).draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }
        // Hue of the saturated, opaque pixels (the disc), and where the white symbol is.
        func measure(_ rep: NSBitmapImageRep) -> (hues: [CGFloat], white: Set<Int>) {
            var hues: [CGFloat] = []
            var white = Set<Int>()
            for y in 0..<side {
                for x in 0..<side {
                    guard let colour = rep.colorAt(x: x, y: y), colour.alphaComponent > 0.9 else { continue }
                    if colour.saturationComponent > 0.6 { hues.append(colour.hueComponent) }
                    if colour.saturationComponent < 0.2, colour.brightnessComponent > 0.9 { white.insert(y * side + x) }
                }
            }
            return (hues, white)
        }
        let low = measure(try render(.low))
        let exhausted = measure(try render(.exhausted))
        // systemOrange sits near 35 degrees of hue (0.10) and systemRed near 3 degrees, in light and dark.
        let orange = low.hues.filter { (0.06...0.15).contains($0) }.count
        let red = exhausted.hues.filter { $0 < 0.04 || $0 > 0.96 }.count
        XCTAssertGreaterThan(low.hues.count, 20, "Low drew too little colour")
        XCTAssertGreaterThan(exhausted.hues.count, 20, "Exhausted drew too little colour")
        XCTAssertGreaterThan(Double(orange) / Double(low.hues.count), 0.9, "Low's disc is orange")
        XCTAssertGreaterThan(Double(red) / Double(exhausted.hues.count), 0.9, "Exhausted's disc is red")
        // The symbol's shape, from the box around its white pixels. Measured on 12 Dec 2026: the "!" is 5 x 23 px and
        // the "x" 19 x 19 px. Comparing the two pixel sets is not enough: the same symbol on orange and on red gives
        // different edge pixels (the gate's mutation C7b stayed green that way).
        func box(_ white: Set<Int>) -> (width: Int, height: Int) {
            let xs = white.map { $0 % side }, ys = white.map { $0 / side }
            return ((xs.max() ?? 0) - (xs.min() ?? 0) + 1, (ys.max() ?? 0) - (ys.min() ?? 0) + 1)
        }
        let bang = box(low.white), cross = box(exhausted.white)
        XCTAssertGreaterThan(low.white.count, 40, "Low draws its white symbol")
        XCTAssertGreaterThan(exhausted.white.count, 40, "Exhausted draws its white symbol")
        XCTAssertGreaterThanOrEqual(bang.height, 3 * bang.width, "Low's symbol is the tall, narrow !: \(bang)")
        XCTAssertEqual(Double(cross.height) / Double(cross.width), 1, accuracy: 0.25, "Exhausted's symbol is the square x: \(cross)")
    }
}
