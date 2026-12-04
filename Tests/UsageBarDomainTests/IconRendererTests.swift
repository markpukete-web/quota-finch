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
}
