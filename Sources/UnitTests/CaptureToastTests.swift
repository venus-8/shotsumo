import AppKit
import XCTest

@testable import ShotSumo

/// `CaptureToast`'s geometry and panel configuration (issue #324) — the one piece of ⌘C/⌘S's new
/// no-editor path a human cannot really eyeball (there is no editor window to point a screenshot
/// at, and the toast fades on its own inside two seconds), but which is fully testable because the
/// unit target is **hosted**: this suite runs inside a real, windowed ShotSumo process, so AppKit
/// is fully available — `NSScreen`, `NSApp.windows` and real Auto Layout all answer for real, the
/// same as they do in `EditorExportTests`.
///
/// `CaptureToast.current` stays `private static` — see that type's own doc comment for why nothing
/// else in the app should be able to reach "the panel currently on screen" — so this suite never
/// weakens that access level to test it. It finds the panel the only way a legitimate outside
/// observer could: filtering `NSApp.windows` by the `HUDView`'s `"capture.hud"` accessibility
/// identifier, the same identifier an XCUITest would key off.
@MainActor
final class CaptureToastTests: XCTestCase {
    private static let identifier = "capture.hud"

    /// However a test finishes — an assertion failure included, since `tearDown` still runs — no
    /// toast may be left on screen. `orderOut`, not `close()`: `CaptureToast.current` privately
    /// still owns the panel and its own fade-out `Task` may still be pending, so forcing an actual
    /// close here risks a use-after-close race against that owner; merely ordering it off screen is
    /// enough to satisfy "nothing visible when the test ends" without touching its lifecycle.
    override func tearDown() async throws {
        for panel in toastPanels() {
            panel.orderOut(nil)
        }
    }

    // MARK: - Sizing

    /// The exact failure mode nobody would notice by eye: a panel whose size came back zero (a
    /// broken constraint, the HUD added to the wrong place) still "shows" a toast — it is just an
    /// invisible one. Comparing against the HUD's own `fittingSize` (recomputed here, after layout
    /// has already run once) ties the assertion to the same value production code sized the panel
    /// from, rather than an arbitrary constant.
    func testShowProducesANonZeroPanelSizedToFitTheText() async throws {
        let text = "Copied to clipboard"
        CaptureToast.show(text, success: true)

        guard let panel = await waitForToastPanel(withLabel: text) else {
            XCTFail("Toast panel never appeared")
            return
        }
        let hud = try XCTUnwrap(panel.contentView as? HUDView, "The panel's content must be the HUDView")

        XCTAssertGreaterThan(panel.frame.width, 40, "A pill sized for real text is far wider than bare padding")
        XCTAssertGreaterThan(panel.frame.height, 10, "A pill sized for real text has real height")
        XCTAssertEqual(panel.frame.width, hud.fittingSize.width, accuracy: 0.5,
                        "The panel must be sized from the HUD's own fitting size")
        XCTAssertEqual(panel.frame.height, hud.fittingSize.height, accuracy: 0.5,
                        "The panel must be sized from the HUD's own fitting size")
    }

    // MARK: - Placement

    /// Mirrors `CaptureToast.frame(for:)`'s own screen-selection rule (the display under the
    /// pointer, falling back to `.main`) so this assertion is exact on whatever machine runs it,
    /// rather than merely "a screen exists somewhere."
    func testPanelIsCenteredAboveTheVisibleFramesBottomEdgeAndFullyInsideIt() async throws {
        let text = "Saved /tmp/example.png"
        CaptureToast.show(text, success: true)

        guard let panel = await waitForToastPanel(withLabel: text) else {
            XCTFail("Toast panel never appeared")
            return
        }
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let visible = try XCTUnwrap(screen?.visibleFrame, "No screen available to place the toast on")

        XCTAssertEqual(panel.frame.midX, visible.midX, accuracy: 0.5,
                        "The toast must be horizontally centred on the screen's visible frame")
        XCTAssertEqual(panel.frame.minY, visible.minY + Theme.Space.xxl, accuracy: 0.5,
                        "The toast must sit above the visible frame's bottom edge by CaptureToast's own inset")
        XCTAssertGreaterThanOrEqual(panel.frame.minX, visible.minX, "Must not spill past the visible frame's left edge")
        XCTAssertLessThanOrEqual(panel.frame.maxX, visible.maxX, "Must not spill past the visible frame's right edge")
        XCTAssertLessThanOrEqual(panel.frame.maxY, visible.maxY, "Must not spill past the visible frame's top edge")
    }

    // MARK: - Focus/click safety

    /// The whole reason ⌘C/⌘S can leave another app frontmost is that nothing about this panel may
    /// ever grab focus or a click. `hidesOnDeactivate` is the one AppKit default that would silently
    /// undo that — see `CaptureToast.show`'s own comment on the line overriding it — so it is
    /// asserted here as explicitly as the others, not left to "the panel merely appeared."
    func testPanelCannotStealFocusOrClicksAndSurvivesDeactivation() async throws {
        let text = "Copy failed"
        CaptureToast.show(text, success: false)

        guard let panel = await waitForToastPanel(withLabel: text) else {
            XCTFail("Toast panel never appeared")
            return
        }

        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel),
                       "A panel that could activate the app would defeat ⌘C/⌘S's whole point")
        XCTAssertTrue(panel.ignoresMouseEvents, "Nothing in the toast is interactive")
        XCTAssertFalse(panel.isKeyWindow, "The toast is shown via orderFrontRegardless, never makeKey")
        XCTAssertFalse(panel.hidesOnDeactivate,
                        "The AppKit default (true) would hide the toast the instant focus leaves ShotSumo")
    }

    // MARK: - Single toast at a time

    func testASecondToastReplacesTheFirstRatherThanStacking() async throws {
        CaptureToast.show("First", success: true)
        guard let firstPanel = await waitForToastPanel(withLabel: "First") else {
            XCTFail("First toast never appeared")
            return
        }

        CaptureToast.show("Second", success: true)
        guard let secondPanel = await waitForToastPanel(withLabel: "Second") else {
            XCTFail("Second toast never appeared")
            return
        }

        XCTAssertFalse(firstPanel.isVisible, "The first toast must be ordered out the moment a second one arrives")
        let onScreen = toastPanels().filter(\.isVisible)
        XCTAssertEqual(onScreen.count, 1, "Exactly one toast panel may be visible at a time")
        XCTAssertTrue(onScreen.first === secondPanel, "The surviving panel must be the second toast, not the first")
    }

    // MARK: - Helpers

    private func toastPanels() -> [NSPanel] {
        NSApp.windows.compactMap { $0 as? NSPanel }.filter {
            ($0.contentView as? HUDView)?.accessibilityIdentifier() == Self.identifier
        }
    }

    /// `CaptureToast.show` is synchronous, so the panel exists the instant it returns — this still
    /// polls rather than reading `toastPanels()` once immediately after, the same defensive shape
    /// every other wait in this suite uses (see `TestSupport.waitUntil`), in case a future change
    /// ever hops off the main actor before presenting.
    private func waitForToastPanel(withLabel label: String, timeout: TimeInterval = 2) async -> NSPanel? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let panel = toastPanels().first(where: { ($0.contentView as? HUDView)?.accessibilityLabel() == label }) {
                return panel
            }
            try? await Task.sleep(for: .milliseconds(20))
        } while Date() < deadline
        return nil
    }
}
