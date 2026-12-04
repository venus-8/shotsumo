import AppKit
import XCTest

@testable import ShotSumo

/// The editor's opening-width floor (issue #173): a capture much smaller than the toolbar needs
/// must still open wide enough to keep the tool picker and the export actions out of the title
/// bar's `»` overflow menu, while a capture already wider than that floor must be completely
/// unaffected by it.
///
/// Builds real `EditorWindowController` windows the same way `EditorExportTests` does — ordered
/// front (so the title-bar toolbar is genuinely built and laid out, which is what
/// `minimumOpeningWidth` reads from) but never made key, so this suite steals no focus either.
@MainActor
final class EditorWindowSizingTests: XCTestCase {
    private var controller: EditorWindowController?

    override func tearDown() async throws {
        // Same as `EditorExportTests`: harmless on an already-closed window
        // (`isReleasedWhenClosed = false`).
        controller?.close()
        controller = nil
    }

    /// The exact bug in issue #173: a capture far narrower than the toolbar needs used to open at
    /// its own tiny width and collapse the tool picker into the overflow menu. It must now open no
    /// narrower than the floor the toolbar itself derived.
    func testTinyCaptureOpensAtLeastAsWideAsTheDerivedFloor() throws {
        let controller = try makeEditor(width: 40, height: 30)
        let floor = controller.minimumOpeningWidth

        XCTAssertGreaterThan(floor, 0, "The derived floor should be a real positive width")
        XCTAssertGreaterThanOrEqual(
            controller.window?.frame.width ?? 0,
            floor,
            "A tiny capture must open no narrower than the toolbar's own derived floor"
        )
    }

    /// A capture already comfortably wider than the floor must open sized to the image, exactly as
    /// before this issue — the floor only ever widens a frame, never narrows or otherwise touches
    /// one that already clears it.
    func testLargeCaptureIsUnaffectedAndOpensSizedToTheImage() throws {
        let pixelWidth = 1600
        let pixelHeight = 1000
        let controller = try makeEditor(width: pixelWidth, height: pixelHeight)
        let floor = controller.minimumOpeningWidth

        // The same host screen `EditorWindowController.init` sizes its window from (the display
        // under the mouse cursor, else `NSScreen.main`), recomputed here rather than reached for
        // inside the controller — this is the one number a caller outside it cannot avoid
        // re-deriving to state the expectation at all. Note it is *not* the controller's
        // `backingScale`, which is the captured display's scale and only reaches the DPI stamp;
        // this fixture is a bare `CGImage` with no source display anyway.
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let scale = screen?.backingScaleFactor ?? 2.0
        let expectedWidth = CGFloat(pixelWidth) / scale

        XCTAssertLessThan(floor, expectedWidth, "Fixture sanity check: the image must exceed the floor")
        XCTAssertEqual(
            controller.window?.frame.width ?? 0,
            expectedWidth,
            accuracy: 1,
            "A capture wider than the floor should still open sized exactly to the image"
        )
    }

    /// The property the issue actually asks for, checked directly against AppKit's own report
    /// rather than through the measurement that derived the floor: at the derived floor, the tool
    /// picker and export items must be in `NSToolbar.visibleItems`, not the `»` overflow menu.
    /// `visibleItems` is the same oracle `EditorToolbar.essentialGroupsMinimumWidth` reads from —
    /// this test does not re-derive anything, it just re-checks the fact after the window is fully
    /// built, the way a person opening the editor would experience it.
    func testEssentialGroupsAreActuallyVisibleAtTheDerivedFloor() throws {
        let controller = try makeEditor(width: 40, height: 30)
        guard let toolbar = controller.window?.toolbar else {
            XCTFail("Window should have installed its toolbar")
            return
        }

        let visibleIDs = Set((toolbar.visibleItems ?? []).map(\.itemIdentifier))
        for id in EditorToolbar.essentialItemIdentifiers {
            XCTAssertTrue(
                visibleIDs.contains(id),
                "\(id.rawValue) must be in NSToolbar.visibleItems at the window's opening width, not collapsed into the overflow menu"
            )
        }
    }

    /// Negative control for the test above: a window well below the floor must actually lose at
    /// least one essential group to the overflow menu — otherwise the positive assertion could pass
    /// vacuously (e.g. if `visibleItems` always reported everything present regardless of width).
    /// Resets to the fixture's own tiny width before jumping down to the narrow trial width — a
    /// direct jump, not a gradual shrink, since AppKit's overflow layout was found (issue #173's PR
    /// discussion) to have real hysteresis: gradually narrowing a window keeps groups reported
    /// visible well below the width a fresh direct jump there actually needs.
    func testWellBelowTheFloorAnEssentialGroupCollapsesIntoOverflow() throws {
        let controller = try makeEditor(width: 40, height: 30)
        guard let window = controller.window, let toolbar = window.toolbar else {
            XCTFail("Window should have installed its toolbar")
            return
        }
        let floor = controller.minimumOpeningWidth

        var reset = window.frame
        reset.size.width = 40
        window.setFrame(reset, display: false)

        var trial = window.frame
        trial.size.width = max(floor - 100, 150)
        window.setFrame(trial, display: false)

        let visibleIDs = Set((toolbar.visibleItems ?? []).map(\.itemIdentifier))
        let missing = EditorToolbar.essentialItemIdentifiers.filter { !visibleIDs.contains($0) }
        XCTAssertFalse(
            missing.isEmpty,
            "A window well narrower than the floor should push at least one essential group into the overflow menu"
        )
    }

    /// The floor has to scale with what the toolbar actually contains, not be a bare constant that
    /// goes stale the moment a group changes — the whole point raised in issue #173. Asserted
    /// against the tool picker's own button count and size token (`Theme.Size.toolbarButton`,
    /// `Tool.allCases`) rather than a re-typed number, so this stays a relationship, not a magic
    /// value: the tool buttons alone, with none of their spacing, dividers, the export group
    /// or the traffic lights counted, are already a lower bound the floor must clear.
    func testFloorScalesWithTheToolbarsOwnToolButtonsRatherThanBeingAConstant() throws {
        let controller = try makeEditor(width: 40, height: 30)
        let floor = controller.minimumOpeningWidth
        let toolButtonsOnly = Theme.Size.toolbarButton * CGFloat(Tool.allCases.count)

        XCTAssertGreaterThan(
            floor,
            toolButtonsOnly,
            "The floor must be derived from the toolbar's real items (plus export + chrome), not just sit at their bare width"
        )
    }

    // MARK: - Helpers

    /// Same shape as `EditorExportTests.makeEditor`: ordered front so the toolbar's title-bar row
    /// is really laid out, never made key so no Dock icon / focus steal happens during `make test`.
    private func makeEditor(width: Int, height: Int) throws -> EditorWindowController {
        let image = try makeFixtureImage(width: width, height: height)
        let controller = EditorWindowController(image: image)
        controller.window?.orderFront(nil)
        self.controller = controller
        return controller
    }
}
