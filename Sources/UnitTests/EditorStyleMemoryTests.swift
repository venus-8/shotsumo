import AppKit
import XCTest

@testable import ShotSumo

/// Persisting and restoring the last used tool, colour, stroke width and (independently, as of
/// issue #280) text size and (independently again, as of issue #277) step badge size across editor
/// windows (issue #203).
///
/// `CanvasView.currentTool`/`currentStyle` and `EditorToolbar`'s own selection state each read
/// `SettingsStore` independently, once, in a property initializer — that is what makes "restore on
/// window open, not on app launch" true for free: a fresh `CanvasView`/`EditorToolbar` is created
/// per opened `EditorWindowController`, so each one re-reads the current stored values. These tests
/// therefore construct `CanvasView` and `EditorToolbar` directly rather than going through
/// `EditorWindowController` — that is the level the restore logic actually lives at, and it is also
/// what keeps this file clear of `EditorWindowController`'s window-sizing code, under change on a
/// sibling branch.
///
/// The key strings are spelled out here rather than read from `SettingsStore`, matching
/// `SettingsStoreTests`'s own stated reasoning: the on-disk name **is** the persistence contract.
@MainActor
final class EditorStyleMemoryTests: XCTestCase {
    private static let rememberKey = "rememberLastToolAndStyle"
    private static let toolKey = "lastUsedTool"
    private static let colorIndexKey = "lastUsedColorIndex"
    private static let sizeIndexKey = "lastUsedSizeIndex"
    // Continuous text size (issue #280) — see `SettingsStore.lastUsedTextSize`.
    private static let textSizeKey = "lastUsedTextSize"
    // The step tool's own remembered ladder index (issue #277, remaining half) — see
    // `SettingsStore.lastUsedStepSizeIndex`.
    private static let stepSizeIndexKey = "lastUsedStepSizeIndex"

    private static let fixtureWidth = 240
    private static let fixtureHeight = 160

    private var defaults = DefaultsSnapshot()

    // `setUp()`/`tearDown()` in their `async` form, not `setUpWithError()`/`tearDownWithError()`:
    // this class is `@MainActor` (so is everything under test), and an override of the synchronous
    // XCTest hooks stays `nonisolated`, which made `defaults` a main-actor-isolated property
    // referenced from a nonisolated context. The async overrides pick up the class's isolation
    // instead — same fix as `CanvasHistoryTests`.
    override func setUp() async throws {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        defaults.restore()
    }

    // MARK: - Toggle default and round trip

    func testRememberDefaultsToOnWhenTheKeyWasNeverSet() {
        defaults.remove(Self.rememberKey)
        XCTAssertTrue(SettingsStore.rememberLastToolAndStyle, "rememberLastToolAndStyle defaults to ON")
    }

    func testRememberTogglePersistsUnderItsDocumentedKey() {
        defaults.capture(Self.rememberKey)
        for value in [false, true] {
            SettingsStore.rememberLastToolAndStyle = value
            XCTAssertEqual(
                UserDefaults.standard.object(forKey: Self.rememberKey) as? Bool, value,
                "rememberLastToolAndStyle should be stored as \(value)"
            )
            XCTAssertEqual(SettingsStore.rememberLastToolAndStyle, value)
        }
    }

    /// Every one of the four remembered values round-trips through the app's real preference
    /// domain, stored under its documented key — the same contract `SettingsStoreTests` asserts for
    /// the existing preferences.
    func testEachRememberedValueRoundTripsThroughItsDocumentedKey() {
        defaults.capture(Self.toolKey)
        defaults.capture(Self.colorIndexKey)
        defaults.capture(Self.sizeIndexKey)
        defaults.capture(Self.textSizeKey)
        defaults.capture(Self.stepSizeIndexKey)

        for tool in Tool.allCases {
            SettingsStore.lastUsedTool = tool
            XCTAssertEqual(UserDefaults.standard.object(forKey: Self.toolKey) as? Int, tool.rawValue)
            XCTAssertEqual(SettingsStore.lastUsedTool, tool)
        }

        for index in Theme.Annotation.all.indices {
            SettingsStore.lastUsedColorIndex = index
            XCTAssertEqual(UserDefaults.standard.object(forKey: Self.colorIndexKey) as? Int, index)
            XCTAssertEqual(SettingsStore.lastUsedColorIndex, index)
        }

        for index in Theme.Stroke.all.indices {
            SettingsStore.lastUsedSizeIndex = index
            XCTAssertEqual(UserDefaults.standard.object(forKey: Self.sizeIndexKey) as? Int, index)
            XCTAssertEqual(SettingsStore.lastUsedSizeIndex, index)
        }

        // A continuous value, not a ladder step (issue #280) — round-tripped at a handful of
        // representative points across the whole clamp range rather than three fixed presets.
        for size: CGFloat in [8, 30, 44, 250, 400] {
            SettingsStore.lastUsedTextSize = size
            XCTAssertEqual(UserDefaults.standard.object(forKey: Self.textSizeKey) as? Double, Double(size))
            XCTAssertEqual(SettingsStore.lastUsedTextSize, size)
        }

        // The step tool's own ladder index (issue #277) — same contract as `lastUsedSizeIndex`
        // above, under its own key, so the two never overwrite each other.
        for index in Theme.Stroke.all.indices {
            SettingsStore.lastUsedStepSizeIndex = index
            XCTAssertEqual(UserDefaults.standard.object(forKey: Self.stepSizeIndexKey) as? Int, index)
            XCTAssertEqual(SettingsStore.lastUsedStepSizeIndex, index)
        }
    }

    // MARK: - First-run and corrupt-value fallbacks

    /// A fresh install (no key ever written) must read back as the historical fixed defaults —
    /// `.rectangle`, colour index 0 (red), size index 1 (medium) — exactly what the issue's "Done
    /// when" clause names as the first-run fallback. `lastUsedTextSize` (issue #280) joins the same
    /// fallback list at `Theme.TextSize.medium`, its own historical default.
    func testFirstRunFallsBackToTheHistoricalFixedDefaults() {
        defaults.remove(Self.toolKey)
        defaults.remove(Self.colorIndexKey)
        defaults.remove(Self.sizeIndexKey)
        defaults.remove(Self.textSizeKey)
        defaults.remove(Self.stepSizeIndexKey)

        XCTAssertEqual(SettingsStore.lastUsedTool, .rectangle)
        XCTAssertEqual(SettingsStore.lastUsedColorIndex, 0)
        XCTAssertEqual(SettingsStore.lastUsedSizeIndex, 1)
        XCTAssertEqual(SettingsStore.lastUsedTextSize, Theme.TextSize.medium)
        XCTAssertEqual(SettingsStore.lastUsedStepSizeIndex, 1)
    }

    /// A tool identifier this build no longer recognises (case renamed/removed) must not crash
    /// `Tool(rawValue:)` — it degrades to the fixed default instead.
    func testUnknownStoredToolFallsBackToRectangle() {
        defaults.set(Self.toolKey, 99)
        XCTAssertEqual(SettingsStore.lastUsedTool, .rectangle)
    }

    /// A value of the wrong on-disk type (e.g. a hand-edited plist, or a future release storing the
    /// tool a different way) must not crash the `as? Int` cast — it degrades the same as absent.
    func testWrongTypeStoredToolFallsBackToRectangle() {
        defaults.set(Self.toolKey, "rectangle")
        XCTAssertEqual(SettingsStore.lastUsedTool, .rectangle)
    }

    func testOutOfRangeColorIndexFallsBackToZero() {
        defaults.set(Self.colorIndexKey, Theme.Annotation.all.count + 5)
        XCTAssertEqual(SettingsStore.lastUsedColorIndex, 0)

        defaults.set(Self.colorIndexKey, -1)
        XCTAssertEqual(SettingsStore.lastUsedColorIndex, 0)
    }

    func testOutOfRangeSizeIndexFallsBackToMedium() {
        defaults.set(Self.sizeIndexKey, Theme.Stroke.all.count + 5)
        XCTAssertEqual(SettingsStore.lastUsedSizeIndex, 1)

        defaults.set(Self.sizeIndexKey, -1)
        XCTAssertEqual(SettingsStore.lastUsedSizeIndex, 1)
    }

    /// `object(forKey:) as? Int` is deliberate, not `integer(forKey:)`: the latter answers `0` for a
    /// missing key, which would default a fresh install to "thin" instead of "medium".
    func testWrongTypeStoredSizeIndexFallsBackToMediumNotZero() {
        defaults.set(Self.sizeIndexKey, "medium")
        XCTAssertEqual(SettingsStore.lastUsedSizeIndex, 1, "A bad value must fall back to medium (1), not thin (0)")
    }

    /// Same fallback contract as `lastUsedSizeIndex` above, for the step tool's own index (issue
    /// #277) — the two must degrade identically, under their own separate keys.
    func testOutOfRangeStepSizeIndexFallsBackToMedium() {
        defaults.set(Self.stepSizeIndexKey, Theme.Stroke.all.count + 5)
        XCTAssertEqual(SettingsStore.lastUsedStepSizeIndex, 1)

        defaults.set(Self.stepSizeIndexKey, -1)
        XCTAssertEqual(SettingsStore.lastUsedStepSizeIndex, 1)
    }

    func testWrongTypeStoredStepSizeIndexFallsBackToMediumNotZero() {
        defaults.set(Self.stepSizeIndexKey, "medium")
        XCTAssertEqual(SettingsStore.lastUsedStepSizeIndex, 1, "A bad value must fall back to medium (1), not thin (0)")
    }

    /// A value of the wrong on-disk type must not crash the `as? Double` cast (same reasoning as
    /// `lastUsedSizeIndex`'s own wrong-type fallback) — it degrades to the historical default.
    func testWrongTypeStoredTextSizeFallsBackToMedium() {
        defaults.set(Self.textSizeKey, "forty-four")
        XCTAssertEqual(SettingsStore.lastUsedTextSize, Theme.TextSize.medium)
    }

    /// A value written by a past build under a wider range, or hand-edited via `defaults write`,
    /// must clamp on the way out rather than handing the canvas a size it can't lay out — the
    /// bounds check the brief for issue #280 asks for explicitly, at both ends.
    func testOutOfRangeTextSizeClampsOnReadBack() {
        defaults.set(Self.textSizeKey, 100_000.0)
        XCTAssertEqual(SettingsStore.lastUsedTextSize, AnnotationStyle.textSizeRange.upperBound)

        defaults.set(Self.textSizeKey, -50.0)
        XCTAssertEqual(SettingsStore.lastUsedTextSize, AnnotationStyle.textSizeRange.lowerBound)
    }

    /// The setter clamps too — a caller handing it an out-of-range value (defensive, since
    /// `EditorToolbar` already clamps before calling in) must not have that value reach disk
    /// unclamped, which would just move the same failure to the next read.
    func testOutOfRangeTextSizeClampsOnWrite() {
        defaults.capture(Self.textSizeKey)

        SettingsStore.lastUsedTextSize = 100_000
        XCTAssertEqual(
            UserDefaults.standard.object(forKey: Self.textSizeKey) as? Double,
            Double(AnnotationStyle.textSizeRange.upperBound)
        )

        SettingsStore.lastUsedTextSize = -50
        XCTAssertEqual(
            UserDefaults.standard.object(forKey: Self.textSizeKey) as? Double,
            Double(AnnotationStyle.textSizeRange.lowerBound)
        )
    }

    // MARK: - Restoring into a freshly opened editor

    /// A `CanvasView` — the stand-in for "an editor window opens" — starts on the remembered tool,
    /// colour, stroke width and text size, not the fixed defaults, when something was remembered
    /// and the toggle is on. The stroke index and the text size are set to values that disagree
    /// with each other on purpose (index 2 is "thick" *and* "large" on the old shared ladder) — the
    /// whole point, since issue #280, is that they no longer have to agree.
    func testCanvasViewStartsFromTheRememberedToolAndStyle() throws {
        defaults.set(Self.rememberKey, true)
        defaults.set(Self.toolKey, Tool.arrow.rawValue)
        defaults.set(Self.colorIndexKey, 2) // amber
        defaults.set(Self.sizeIndexKey, 2) // thick
        defaults.set(Self.textSizeKey, 50.0) // deliberately not Theme.TextSize.all[2] (68)
        defaults.set(Self.stepSizeIndexKey, 0) // thin — deliberately disagrees with sizeIndexKey too

        let canvas = try makeCanvas()

        XCTAssertEqual(canvas.currentTool, .arrow)
        XCTAssertEqual(canvas.currentStyle.color, Theme.Annotation.cgColor(Theme.Annotation.all[2]))
        XCTAssertEqual(canvas.currentStyle.lineWidth, Theme.Stroke.all[2])
        XCTAssertEqual(
            canvas.currentStyle.fontSize, 50,
            "The text tool's size is its own stored value (issue #280), independent of the stroke index"
        )
        XCTAssertEqual(
            canvas.currentStyle.stepSize, Theme.Stroke.all[0],
            "The step tool's badge size is its own stored value (issue #277), independent of the stroke index"
        )
    }

    /// Same restore, asserted on `EditorToolbar`'s own selection state — the issue is explicit that
    /// the toolbar must visually reflect the restored choice, not just the canvas underneath it.
    func testEditorToolbarStartsFromTheRememberedToolAndStyle() {
        defaults.set(Self.rememberKey, true)
        defaults.set(Self.toolKey, Tool.arrow.rawValue)
        defaults.set(Self.colorIndexKey, 2)
        defaults.set(Self.sizeIndexKey, 2)
        defaults.set(Self.textSizeKey, 50.0)
        defaults.set(Self.stepSizeIndexKey, 0)

        let toolbar = EditorToolbar()

        XCTAssertEqual(toolbar.selectedToolForTesting, .arrow)
        XCTAssertEqual(toolbar.selectedColorIndexForTesting, 2)
        XCTAssertEqual(toolbar.selectedSizeIndexForTesting, 2)
        XCTAssertEqual(toolbar.selectedTextSizeForTesting, 50)
        XCTAssertEqual(toolbar.selectedStepSizeIndexForTesting, 0)
    }

    /// The two independent restores above must agree with each other — a `CanvasView` and an
    /// `EditorToolbar` built for the same opened window read the same stored values and must land on
    /// the same tool/colour/stroke/text-size/step-size, which is the whole of what the issue's
    /// "Done when" clause asks for.
    func testCanvasAndToolbarAgreeOnTheRestoredChoice() throws {
        defaults.set(Self.rememberKey, true)
        defaults.set(Self.toolKey, Tool.blur.rawValue)
        defaults.set(Self.colorIndexKey, 3) // green
        defaults.set(Self.sizeIndexKey, 0) // thin
        defaults.set(Self.textSizeKey, 120.0)
        defaults.set(Self.stepSizeIndexKey, 2) // thick

        let canvas = try makeCanvas()
        let toolbar = EditorToolbar()

        XCTAssertEqual(canvas.currentTool, toolbar.selectedToolForTesting)
        XCTAssertEqual(canvas.currentTool, .blur)

        let expectedColor = Theme.Annotation.cgColor(Theme.Annotation.all[toolbar.selectedColorIndexForTesting])
        XCTAssertEqual(canvas.currentStyle.color, expectedColor)

        let expectedWidth = Theme.Stroke.all[toolbar.selectedSizeIndexForTesting]
        XCTAssertEqual(canvas.currentStyle.lineWidth, expectedWidth)

        XCTAssertEqual(canvas.currentStyle.fontSize, toolbar.selectedTextSizeForTesting)
        XCTAssertEqual(canvas.currentStyle.fontSize, 120)

        let expectedStepSize = Theme.Stroke.all[toolbar.selectedStepSizeIndexForTesting]
        XCTAssertEqual(canvas.currentStyle.stepSize, expectedStepSize)
        XCTAssertEqual(canvas.currentStyle.stepSize, Theme.Stroke.all[2])
    }

    // MARK: - Toggle off: restore defaults, record nothing

    /// With the toggle off, a freshly opened editor ignores whatever is stored and starts on the
    /// fixed defaults again — both for the canvas and for the toolbar's own chrome.
    func testToggleOffRestoresTheFixedDefaultsEvenWithSomethingRemembered() throws {
        defaults.set(Self.rememberKey, false)
        defaults.set(Self.toolKey, Tool.arrow.rawValue)
        defaults.set(Self.colorIndexKey, 3)
        defaults.set(Self.sizeIndexKey, 2)
        defaults.set(Self.textSizeKey, 200.0)
        defaults.set(Self.stepSizeIndexKey, 2)

        let canvas = try makeCanvas()
        XCTAssertEqual(canvas.currentTool, .rectangle)
        XCTAssertEqual(canvas.currentStyle.color, AnnotationStyle.default.color)
        XCTAssertEqual(canvas.currentStyle.lineWidth, AnnotationStyle.default.lineWidth)
        XCTAssertEqual(canvas.currentStyle.fontSize, Theme.TextSize.medium)
        XCTAssertEqual(canvas.currentStyle.stepSize, AnnotationStyle.default.stepSize)

        let toolbar = EditorToolbar()
        XCTAssertEqual(toolbar.selectedToolForTesting, .rectangle)
        XCTAssertEqual(toolbar.selectedColorIndexForTesting, 0)
        XCTAssertEqual(toolbar.selectedSizeIndexForTesting, 1)
        XCTAssertEqual(toolbar.selectedTextSizeForTesting, Theme.TextSize.medium)
        XCTAssertEqual(toolbar.selectedStepSizeIndexForTesting, 1)
    }

    /// With the toggle off, picking a tool/colour/size in the toolbar still updates its own visible
    /// selection (the session the user is in right now still responds to their clicks) but must not
    /// write anything back into `SettingsStore` — the other half of "nothing new is recorded while
    /// it is off".
    func testToggleOffMeansATapStillSelectsButRecordsNothing() {
        defaults.set(Self.rememberKey, false)
        defaults.capture(Self.toolKey)
        defaults.capture(Self.colorIndexKey)
        defaults.capture(Self.sizeIndexKey)
        defaults.capture(Self.textSizeKey)
        let toolBefore = SettingsStore.lastUsedTool
        let colorBefore = SettingsStore.lastUsedColorIndex
        let sizeBefore = SettingsStore.lastUsedSizeIndex
        let textSizeBefore = SettingsStore.lastUsedTextSize

        let toolbar = EditorToolbar()
        toolbar.simulateToolTapForTesting(.arrow)
        toolbar.simulateColorTapForTesting(3)
        toolbar.simulateSizeTapForTesting(2)
        toolbar.simulateTextSizeTypedForTesting("120")

        XCTAssertEqual(toolbar.selectedToolForTesting, .arrow, "The live session still follows the tap")
        XCTAssertEqual(toolbar.selectedColorIndexForTesting, 3)
        XCTAssertEqual(toolbar.selectedSizeIndexForTesting, 2)
        XCTAssertEqual(toolbar.selectedTextSizeForTesting, 120)

        XCTAssertEqual(SettingsStore.lastUsedTool, toolBefore, "Nothing should be recorded while the toggle is off")
        XCTAssertEqual(SettingsStore.lastUsedColorIndex, colorBefore)
        XCTAssertEqual(SettingsStore.lastUsedSizeIndex, sizeBefore)
        XCTAssertEqual(SettingsStore.lastUsedTextSize, textSizeBefore)
    }

    // MARK: - Toggle on: a tap records immediately (not on window close)

    /// With the toggle on, a toolbar tap records the choice right away — the fix for issue #203 is
    /// specifically that a capture ending in ⌘C (which closes the window) must not lose the choice,
    /// so recording cannot wait for any "on close" hook.
    func testToggleOnMeansATapRecordsImmediately() {
        defaults.set(Self.rememberKey, true)
        defaults.capture(Self.toolKey)
        defaults.capture(Self.colorIndexKey)
        defaults.capture(Self.sizeIndexKey)
        defaults.capture(Self.textSizeKey)
        SettingsStore.lastUsedTool = .rectangle
        SettingsStore.lastUsedColorIndex = 0
        SettingsStore.lastUsedSizeIndex = 1
        SettingsStore.lastUsedTextSize = Theme.TextSize.medium

        let toolbar = EditorToolbar()
        toolbar.simulateToolTapForTesting(.arrow)
        XCTAssertEqual(SettingsStore.lastUsedTool, .arrow)

        toolbar.simulateColorTapForTesting(4)
        XCTAssertEqual(SettingsStore.lastUsedColorIndex, 4)

        toolbar.simulateSizeTapForTesting(0)
        XCTAssertEqual(SettingsStore.lastUsedSizeIndex, 0)

        toolbar.simulateTextSizeTypedForTesting("120")
        XCTAssertEqual(SettingsStore.lastUsedTextSize, 120)
    }

    /// The remember toggle governs the step tool's own size too, not just the shape/text/colour
    /// values the two tests above cover (issue #277): off means a tap still updates the live
    /// selection but records nothing, on means it records immediately.
    func testRememberToggleGovernsStepSizeRecordingToo() {
        defaults.capture(Self.stepSizeIndexKey)

        defaults.set(Self.rememberKey, false)
        var toolbar = EditorToolbar()
        let before = SettingsStore.lastUsedStepSizeIndex
        toolbar.simulateToolTapForTesting(.step)
        toolbar.simulateSizeTapForTesting(2)
        XCTAssertEqual(toolbar.selectedStepSizeIndexForTesting, 2, "The live session still follows the tap")
        XCTAssertEqual(SettingsStore.lastUsedStepSizeIndex, before, "Nothing should be recorded while the toggle is off")

        defaults.set(Self.rememberKey, true)
        toolbar = EditorToolbar()
        toolbar.simulateToolTapForTesting(.step)
        toolbar.simulateSizeTapForTesting(0)
        XCTAssertEqual(SettingsStore.lastUsedStepSizeIndex, 0)
    }

    // MARK: - Text size (issue #280)

    /// A typed value round-trips through `SettingsStore` exactly like a preset would — the brief's
    /// first explicit test ask.
    func testTypedTextSizeRoundTripsThroughSettingsStore() {
        defaults.set(Self.rememberKey, true)
        defaults.capture(Self.textSizeKey)

        let toolbar = EditorToolbar()
        toolbar.simulateTextSizeTypedForTesting("200")

        XCTAssertEqual(toolbar.selectedTextSizeForTesting, 200)
        XCTAssertEqual(SettingsStore.lastUsedTextSize, 200)
    }

    /// Typing (or stepping) past either end of `AnnotationStyle.textSizeRange` clamps rather than
    /// accepting the raw value — asserted at both ends, as the brief asks explicitly.
    func testTypedAndSteppedTextSizeClampAtBothEnds() {
        defaults.set(Self.rememberKey, true)
        defaults.capture(Self.textSizeKey)
        let toolbar = EditorToolbar()

        toolbar.simulateTextSizeTypedForTesting("5")
        XCTAssertEqual(toolbar.selectedTextSizeForTesting, AnnotationStyle.textSizeRange.lowerBound)

        toolbar.simulateTextSizeTypedForTesting("1000")
        XCTAssertEqual(toolbar.selectedTextSizeForTesting, AnnotationStyle.textSizeRange.upperBound)

        toolbar.simulateTextSizeTypedForTesting("\(Int(AnnotationStyle.textSizeRange.lowerBound))")
        toolbar.simulateTextSizeStepForTesting(direction: -1)
        XCTAssertEqual(
            toolbar.selectedTextSizeForTesting, AnnotationStyle.textSizeRange.lowerBound,
            "Stepping down from the floor must not go below it"
        )

        toolbar.simulateTextSizeTypedForTesting("\(Int(AnnotationStyle.textSizeRange.upperBound))")
        toolbar.simulateTextSizeStepForTesting(direction: 1)
        XCTAssertEqual(
            toolbar.selectedTextSizeForTesting, AnnotationStyle.textSizeRange.upperBound,
            "Stepping up from the ceiling must not go above it"
        )
    }

    /// A preset menu item (Small/Medium/Large, reachable from the size item's overflow menu while
    /// `.text` is selected — issue #280) sets the *exact* ladder value, not an index.
    func testPresetMenuItemSetsTheExactLadderValue() {
        defaults.set(Self.rememberKey, true)
        defaults.capture(Self.textSizeKey)
        let toolbar = EditorToolbar()

        for (index, expected) in Theme.TextSize.all.enumerated() {
            toolbar.simulateTextSizePresetForTesting(index)
            XCTAssertEqual(toolbar.selectedTextSizeForTesting, expected)
            XCTAssertEqual(SettingsStore.lastUsedTextSize, expected)
        }
    }

    /// The regression issue #280 exists to fix, pinned so it cannot silently come back: switching
    /// tools — including cycling through every shape tool and its own stroke-width picks — must
    /// never change the text tool's remembered size. Before #280 this would fail, because the two
    /// ladders shared one index.
    func testSwitchingToolsNoLongerChangesTheTextSize() {
        defaults.set(Self.rememberKey, true)
        defaults.capture(Self.toolKey)
        defaults.capture(Self.sizeIndexKey)
        defaults.capture(Self.textSizeKey)
        defaults.capture(Self.stepSizeIndexKey)
        let toolbar = EditorToolbar()

        toolbar.simulateToolTapForTesting(.text)
        toolbar.simulateTextSizeTypedForTesting("133")
        XCTAssertEqual(toolbar.selectedTextSizeForTesting, 133)

        for tool in Tool.allCases where tool != .text {
            toolbar.simulateToolTapForTesting(tool)
            for index in Theme.Stroke.all.indices {
                toolbar.simulateSizeTapForTesting(index)
            }
            XCTAssertEqual(
                toolbar.selectedTextSizeForTesting, 133,
                "Picking a stroke width for \(tool) must not touch the text tool's remembered size"
            )
        }

        toolbar.simulateToolTapForTesting(.text)
        XCTAssertEqual(toolbar.selectedTextSizeForTesting, 133, "Coming back to .text must still show 133")
    }

    /// The same regression, for the OTHER half of issue #277: switching tools — including cycling
    /// through every shape tool (and `.text`) and its own picks — must never change the step tool's
    /// remembered badge size, and picking a step size must never change the shape tools' shared
    /// `selectedSizeIndex` either. Before this fix both directions would fail, because `.step` read
    /// and wrote the same index the shape tools did.
    func testSwitchingToolsNoLongerChangesTheStepSize() {
        defaults.set(Self.rememberKey, true)
        defaults.capture(Self.toolKey)
        defaults.capture(Self.sizeIndexKey)
        defaults.capture(Self.textSizeKey)
        defaults.capture(Self.stepSizeIndexKey)
        let toolbar = EditorToolbar()

        toolbar.simulateToolTapForTesting(.step)
        toolbar.simulateSizeTapForTesting(2) // thick, on the step tool's own ladder
        XCTAssertEqual(toolbar.selectedStepSizeIndexForTesting, 2)

        for tool in Tool.allCases where tool != .step && tool != .text {
            toolbar.simulateToolTapForTesting(tool)
            for index in Theme.Stroke.all.indices {
                toolbar.simulateSizeTapForTesting(index)
            }
            XCTAssertEqual(
                toolbar.selectedStepSizeIndexForTesting, 2,
                "Picking a stroke width for \(tool) must not touch the step tool's remembered badge size"
            )
        }

        toolbar.simulateToolTapForTesting(.step)
        XCTAssertEqual(toolbar.selectedStepSizeIndexForTesting, 2, "Coming back to .step must still show thick")

        // And the reverse direction: picking a step size must not leak into the shape tools' index.
        toolbar.simulateToolTapForTesting(.rectangle)
        toolbar.simulateSizeTapForTesting(0)
        XCTAssertEqual(toolbar.selectedSizeIndexForTesting, 0)

        toolbar.simulateToolTapForTesting(.step)
        toolbar.simulateSizeTapForTesting(2)
        XCTAssertEqual(
            toolbar.selectedSizeIndexForTesting, 0,
            "Picking a step size must not touch the shape tools' remembered stroke width"
        )
    }

    /// `.blur`'s size control is disabled, not merely inert (issue #277's "visibly unavailable"
    /// half): every other non-text tool keeps it live, including `.spotlight` (#279 gave stroke
    /// width a use for its outline) and `.step` (its own badge-size ladder, #277).
    func testSizeControlIsDisabledOnlyForBlur() {
        let toolbar = EditorToolbar()
        toolbar.forceBuildItemsForTesting() // the buttons `sizeControlEnabledForTesting` reads don't exist until built
        for tool in Tool.allCases {
            toolbar.simulateToolTapForTesting(tool)
            XCTAssertEqual(
                toolbar.sizeControlEnabledForTesting, tool != .blur,
                "\(tool.title)'s size control should be \(tool == .blur ? "disabled" : "enabled")"
            )
        }
    }

    /// A typed fractional value resolves to a whole number rather than being stored as-is —
    /// `parseTextSize`'s doc comment promises whole pixels, and a stored fraction would drift from
    /// what the field itself displays (`Int(selectedTextSize.rounded())`) and could never match a
    /// preset's exact-value checkmark.
    func testTypedFractionalTextSizeResolvesToAWholeNumber() {
        defaults.set(Self.rememberKey, true)
        defaults.capture(Self.textSizeKey)
        let toolbar = EditorToolbar()

        toolbar.simulateTextSizeTypedForTesting("44.7")

        XCTAssertEqual(toolbar.selectedTextSizeForTesting, 45, "44.7 rounds to the nearest whole pixel")
        XCTAssertEqual(
            toolbar.selectedTextSizeForTesting, CGFloat(Int(toolbar.selectedTextSizeForTesting.rounded())),
            "The stored size must already be whole, matching what the field itself would display"
        )
    }

    // MARK: - Helpers

    private func makeCanvas() throws -> CanvasView {
        let image = try makeFixtureImage(width: Self.fixtureWidth, height: Self.fixtureHeight)
        return CanvasView(image: image, backingScaleFactor: 1.0)
    }
}
