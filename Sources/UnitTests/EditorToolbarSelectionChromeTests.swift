import XCTest

@testable import ShotSumo

/// Toolbar selected-tool highlight rules (issue #370).
@MainActor
final class EditorToolbarSelectionChromeTests: XCTestCase {

    func testToolStackUsesGlassCapsuleEndPadding() {
        XCTAssertEqual(EditorToolbar.toolGlassCapsuleEndPadding, Theme.Size.toolbarButton / 2)
    }

    func testRefreshChromePaintsSelectionInDrawNotSubviews() {
        let toolbar = EditorToolbar()
        toolbar.forceBuildItemsForTesting()

        guard let first = toolbar.toolButtonsForTesting.first as? ToolbarIconButton else {
            XCTFail("tool buttons should be ToolbarIconButton instances")
            return
        }

        toolbar.simulateToolTapForTesting(.rectangle)
        XCTAssertTrue(first.isSelectionHighlightedForTesting)
        XCTAssertNil(first.layer?.backgroundColor)
        // Lock badges are the only subviews on free tools; selection is not a subview.
        XCTAssertTrue(first.subviews.isEmpty)
    }
}
