import CoreGraphics
import XCTest

@testable import ShotSumo

/// Pure geometry for editor window bottom corners (issue #370).
final class EditorWindowChromeTests: XCTestCase {

    func testConcentricRadiusShrinksWithInset() {
        XCTAssertEqual(EditorWindowChrome.concentricCornerRadius(outer: 12, inset: 0.5), 11.5)
        XCTAssertEqual(EditorWindowChrome.concentricCornerRadius(outer: 12, inset: 1.5), 10.5)
        XCTAssertEqual(EditorWindowChrome.concentricCornerRadius(outer: 2, inset: 5), 0)
    }

    func testBottomRoundedRectPathClampsRadiusToRect() {
        let tiny = CGRect(x: 0, y: 0, width: 10, height: 10)
        let path = EditorWindowChrome.bottomRoundedRectPath(in: tiny, cornerRadius: 100)
        let box = path.boundingBox
        XCTAssertEqual(box.width, 10, accuracy: 0.01)
        XCTAssertEqual(box.height, 10, accuracy: 0.01)
    }

    func testBottomEdgeStrokePathMatchesOverlayInsets() {
        let rect = CGRect(x: 0, y: 0, width: 200, height: 100)
        let outer = Theme.Radius.window
        for inset: CGFloat in [0.5, 1.5] {
            let insetRect = rect.insetBy(dx: inset, dy: inset)
            let radius = EditorWindowChrome.concentricCornerRadius(outer: outer, inset: inset)
            let path = EditorWindowChrome.bottomEdgeStrokePath(in: insetRect, cornerRadius: radius)
            XCTAssertFalse(path.isEmpty)
            XCTAssertEqual(path.boundingBox.minY, insetRect.minY, accuracy: 0.01)
        }
    }
}
