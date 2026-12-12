import AppKit
import Foundation

/// Draws the Quota Finch glyph for the menu bar item, the popover header and About.
/// The app icon is not drawn here: since 21 Nov 2026 `build.sh` compiles it from
/// `Resources/AppIcon.icon` with `actool`.
public enum IconRenderer {
    /// Creates a monochrome template image of the finch silhouette for the menu bar
    /// and popover header. Marked `isTemplate = true` so macOS tints it according
    /// to the current appearance.
    public static func finchTemplateImage(size: NSSize = NSSize(width: 18, height: 18)) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            drawFinch(in: rect, color: .black)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Which badge the menu bar finch carries. The rule that picks one is `MenuBarAttention`.
    public enum Badge: Sendable {
        case low
        case exhausted
    }

    /// Where the badge sits in the 18 pt menu bar box, y up. Top right is the one corner that leaves Quill A whole
    /// (Mark, 12 Dec 2026): the glyph has no ink within 4.6 pt of this centre, so the badge needs no cut-out in the
    /// finch, and the button keeps today's template image (`IconRendererTests`, 12 Dec 2026). Placed on the real bar
    /// on 12 Dec 2026 (`scratch/icon-attention-2026-12-12/DRAWING-PROBE.md`).
    static let badgeCentre = NSPoint(x: 14.3, y: 13.7)
    static let badgeClearRadius: CGFloat = 4.6
    static let badgeDiameter: CGFloat = 7.4

    /// The badge alone, in colour, in an 18 pt box the same as the finch's, so a view that centres it over the button
    /// puts it in its place over the finch. Not a template: the bar would tint it.
    public static func badgeImage(_ badge: Badge) -> NSImage {
        let exhausted = badge == .exhausted
        let configuration = NSImage.SymbolConfiguration(pointSize: badgeDiameter, weight: .bold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white, exhausted ? .systemRed : .systemOrange]))
        let symbol = NSImage(
            systemSymbolName: exhausted ? "xmark.circle.fill" : "exclamationmark.circle.fill",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(configuration)
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            let half = badgeDiameter / 2
            symbol?.draw(in: NSRect(x: badgeCentre.x - half, y: badgeCentre.y - half, width: badgeDiameter, height: badgeDiameter))
            return true
        }
        image.isTemplate = false
        return image
    }

    /// Draws the shared finch vector silhouette into the given rectangle with the specified color.
    public static func drawFinch(in rect: NSRect, color: NSColor? = nil) {
        let path = finchPath(in: rect)
        (color ?? NSColor.labelColor).setFill()
        path.fill()
    }

    /// Constructs the finch glyph, "Quill A": a small songbird facing left, with a pale breast band and
    /// an eye, drawn with the even-odd rule so the band is a gap and the eye is ink inside it.
    ///
    /// The statements are generated, not written by hand. They are a trace of the menu bar glyph in
    /// Astra's concept 09, which Mark picked on 21 Nov 2026, with the legs removed: at 18 pt they blurred.
    /// Traced with potrace 1.16 (`-t 100 -O 0.6 -a 1.2`: 54 curves; the defaults gave about 90 and kept
    /// the generated picture's lumps). Coordinates are fractions of `rect`, y up. The glyph is centred by
    /// its bounds and is 16.4 pt wide in the 18 pt menu bar box.
    ///
    /// To change the shape, do not edit the numbers. `scratch/quill-icon-2026-11-21/build.sh` regenerates
    /// `quill-statements.txt` from `scratch/quill-icon-2026-11-21/source/09-quill-glyph.png`.
    public static func finchPath(in rect: NSRect) -> NSBezierPath {
        let path = NSBezierPath()
        path.windingRule = .evenOdd

        func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: rect.minX + rect.width * x, y: rect.minY + rect.height * y)
        }

        path.move(to: pt(0.279, 0.8533))
        path.curve(to: pt(0.1305, 0.7544), controlPoint1: pt(0.2069, 0.8457), controlPoint2: pt(0.1432, 0.8032))
        path.curve(to: pt(0.124, 0.746), controlPoint1: pt(0.129, 0.7486), controlPoint2: pt(0.129, 0.7486))
        path.curve(to: pt(0.0458, 0.6807), controlPoint1: pt(0.0981, 0.7325), controlPoint2: pt(0.0589, 0.6998))
        path.curve(to: pt(0.0576, 0.6725), controlPoint1: pt(0.0432, 0.6768), controlPoint2: pt(0.0432, 0.6768))
        path.curve(to: pt(0.139, 0.6073), controlPoint1: pt(0.1262, 0.6521), controlPoint2: pt(0.139, 0.6418))
        path.curve(to: pt(0.1183, 0.546), controlPoint1: pt(0.139, 0.5867), controlPoint2: pt(0.1363, 0.5788))
        path.curve(to: pt(0.0793, 0.4107), controlPoint1: pt(0.0862, 0.4876), controlPoint2: pt(0.0781, 0.4596))
        path.curve(to: pt(0.2202, 0.1897), controlPoint1: pt(0.0814, 0.3235), controlPoint2: pt(0.1335, 0.2418))
        path.curve(to: pt(0.2566, 0.171), controlPoint1: pt(0.2325, 0.1823), controlPoint2: pt(0.2545, 0.171))
        path.curve(to: pt(0.2839, 0.1627), controlPoint1: pt(0.2572, 0.171), controlPoint2: pt(0.2695, 0.1672))
        path.curve(to: pt(0.427, 0.1484), controlPoint1: pt(0.3352, 0.1463), controlPoint2: pt(0.3799, 0.1419))
        path.curve(to: pt(0.457, 0.1492), controlPoint1: pt(0.4304, 0.1488), controlPoint2: pt(0.444, 0.1493))
        path.curve(to: pt(0.4883, 0.1543), controlPoint1: pt(0.4808, 0.1491), controlPoint2: pt(0.4808, 0.1491))
        path.curve(to: pt(0.5273, 0.1715), controlPoint1: pt(0.4984, 0.1612), controlPoint2: pt(0.5053, 0.1643))
        path.curve(to: pt(0.6282, 0.2197), controlPoint1: pt(0.5646, 0.1838), controlPoint2: pt(0.5893, 0.1956))
        path.curve(to: pt(0.6764, 0.2534), controlPoint1: pt(0.638, 0.2258), controlPoint2: pt(0.6432, 0.2294))
        path.curve(to: pt(0.7556, 0.2921), controlPoint1: pt(0.7199, 0.2846), controlPoint2: pt(0.7286, 0.2889))
        path.curve(to: pt(0.8792, 0.2762), controlPoint1: pt(0.7807, 0.2951), controlPoint2: pt(0.7909, 0.2938))
        path.curve(to: pt(0.9481, 0.2634), controlPoint1: pt(0.9387, 0.2644), controlPoint2: pt(0.9474, 0.2628))
        path.curve(to: pt(0.9418, 0.2854), controlPoint1: pt(0.9493, 0.2647), controlPoint2: pt(0.9455, 0.2777))
        path.curve(to: pt(0.8952, 0.3273), controlPoint1: pt(0.9323, 0.3043), controlPoint2: pt(0.9202, 0.3152))
        path.curve(to: pt(0.855, 0.3412), controlPoint1: pt(0.8808, 0.3342), controlPoint2: pt(0.8607, 0.3412))
        path.curve(to: pt(0.8659, 0.3437), controlPoint1: pt(0.8509, 0.3412), controlPoint2: pt(0.8553, 0.3422))
        path.curve(to: pt(0.9134, 0.3529), controlPoint1: pt(0.8816, 0.346), controlPoint2: pt(0.9069, 0.3509))
        path.curve(to: pt(0.9479, 0.3916), controlPoint1: pt(0.9222, 0.3557), controlPoint2: pt(0.9278, 0.3618))
        path.curve(to: pt(0.9524, 0.4061), controlPoint1: pt(0.9568, 0.4048), controlPoint2: pt(0.9574, 0.407))
        path.curve(to: pt(0.8914, 0.3965), controlPoint1: pt(0.9494, 0.4056), controlPoint2: pt(0.9165, 0.4004))
        path.curve(to: pt(0.7744, 0.3962), controlPoint1: pt(0.8292, 0.3868), controlPoint2: pt(0.8043, 0.3867))
        path.curve(to: pt(0.6344, 0.5117), controlPoint1: pt(0.739, 0.4075), controlPoint2: pt(0.7103, 0.4312))
        path.curve(to: pt(0.5661, 0.5821), controlPoint1: pt(0.6188, 0.5283), controlPoint2: pt(0.588, 0.56))
        path.curve(to: pt(0.4778, 0.706), controlPoint1: pt(0.5055, 0.6434), controlPoint2: pt(0.5005, 0.6504))
        path.curve(to: pt(0.4186, 0.8057), controlPoint1: pt(0.4564, 0.7584), controlPoint2: pt(0.4425, 0.7816))
        path.curve(to: pt(0.279, 0.8533), controlPoint1: pt(0.3808, 0.8436), controlPoint2: pt(0.335, 0.8592))
        path.close()
        path.move(to: pt(0.2718, 0.7867))
        path.curve(to: pt(0.37, 0.6476), controlPoint1: pt(0.3335, 0.7765), controlPoint2: pt(0.3848, 0.7039))
        path.curve(to: pt(0.3092, 0.5696), controlPoint1: pt(0.3638, 0.624), controlPoint2: pt(0.357, 0.6154))
        path.curve(to: pt(0.2695, 0.521), controlPoint1: pt(0.2874, 0.5486), controlPoint2: pt(0.2772, 0.5363))
        path.curve(to: pt(0.2638, 0.4222), controlPoint1: pt(0.2552, 0.4924), controlPoint2: pt(0.2528, 0.4522))
        path.curve(to: pt(0.3586, 0.3051), controlPoint1: pt(0.278, 0.3836), controlPoint2: pt(0.3152, 0.3376))
        path.curve(to: pt(0.4181, 0.2663), controlPoint1: pt(0.3762, 0.2919), controlPoint2: pt(0.3959, 0.2791))
        path.curve(to: pt(0.4796, 0.2388), controlPoint1: pt(0.4328, 0.2578), controlPoint2: pt(0.4673, 0.2425))
        path.curve(to: pt(0.4773, 0.2319), controlPoint1: pt(0.4842, 0.2374), controlPoint2: pt(0.4841, 0.2374))
        path.curve(to: pt(0.2731, 0.2385), controlPoint1: pt(0.4209, 0.1862), controlPoint2: pt(0.3473, 0.1887))
        path.curve(to: pt(0.1483, 0.4044), controlPoint1: pt(0.2043, 0.2847), controlPoint2: pt(0.1563, 0.3484))
        path.curve(to: pt(0.1733, 0.5297), controlPoint1: pt(0.1422, 0.4466), controlPoint2: pt(0.1501, 0.4863))
        path.curve(to: pt(0.1842, 0.5512), controlPoint1: pt(0.1776, 0.5378), controlPoint2: pt(0.1825, 0.5475))
        path.curve(to: pt(0.1517, 0.6564), controlPoint1: pt(0.2017, 0.5911), controlPoint2: pt(0.19, 0.6289))
        path.curve(to: pt(0.1514, 0.6631), controlPoint1: pt(0.1438, 0.662), controlPoint2: pt(0.1439, 0.6619))
        path.curve(to: pt(0.1749, 0.6815), controlPoint1: pt(0.1741, 0.6668), controlPoint2: pt(0.1751, 0.6675))
        path.curve(to: pt(0.1526, 0.7339), controlPoint1: pt(0.1747, 0.6976), controlPoint2: pt(0.1667, 0.7164))
        path.line(to: pt(0.147, 0.7409))
        path.line(to: pt(0.156, 0.7498))
        path.curve(to: pt(0.2718, 0.7867), controlPoint1: pt(0.1877, 0.7809), controlPoint2: pt(0.2284, 0.7939))
        path.close()
        path.move(to: pt(0.2258, 0.7467))
        path.curve(to: pt(0.2003, 0.7057), controlPoint1: pt(0.2071, 0.7424), controlPoint2: pt(0.1931, 0.7198))
        path.curve(to: pt(0.2402, 0.6964), controlPoint1: pt(0.2059, 0.6947), controlPoint2: pt(0.2268, 0.6898))
        path.curve(to: pt(0.2538, 0.7401), controlPoint1: pt(0.2579, 0.7052), controlPoint2: pt(0.2656, 0.7297))
        path.curve(to: pt(0.2258, 0.7467), controlPoint1: pt(0.247, 0.746), controlPoint2: pt(0.2351, 0.7487))
        path.close()

        return path
    }
}
