import AppKit
import XCTest

@testable import ShotSumo

/// Annotation history: committing a stroke, undoing it, redoing it.
///
/// Moved out of XCUITest (issue #157). Nothing here is visual — the assertion was always "how many
/// committed annotations does the canvas hold", which `CanvasView` exposes to the export path as
/// `exportSnapshot.annotations`. The UI suite had to read it back out of the accessibility tree
/// (`accessibilityValue()`) because it was looking at the canvas from another process; in-process
/// the snapshot itself is readable, and it is the more honest assertion of the two — it is exactly
/// what an export would flatten.
///
/// What stayed in XCUITest is the part this cannot replace: that a real mouse drag on a real
/// toolbar-selected tool produces a stroke (`testDrawingToolsCreateAnnotations`). The drags below
/// are synthesized `NSEvent`s delivered straight to the view, which proves the canvas's own
/// mouse-handling and history logic but says nothing about hit-testing or the toolbar.
@MainActor
final class CanvasHistoryTests: XCTestCase {
    /// Fixture pixel size. Small on purpose: nothing here is ever put on screen, and a bigger
    /// bitmap would only make the commit repaint slower.
    private static let fixtureWidth = 240
    private static let fixtureHeight = 160

    // This suite is hosted inside the real app (see `TestSupport`'s file doc), so `CanvasView`'s
    // property initializers read the same `app.shotsumo` defaults a person using the installed app
    // last wrote (issue #287): `currentTool` seeds from `SettingsStore.lastUsedTool` whenever
    // `rememberLastToolAndStyle` is on, which is the default. Every test below drags without first
    // choosing a tool, on the assumption that the canvas opens on a drag tool — true only by luck of
    // whatever the owner last used the app with. Pinning `rememberLastToolAndStyle` off (rather than
    // `lastUsedTool` itself) is the narrower fix: `CanvasView`'s init already falls back to the fixed
    // `.rectangle`/`.default` pair for both `currentTool` and `currentStyle` when the toggle is off,
    // so one key neutralises all four `lastUsed*` values at once instead of pinning them one by one.
    private static let rememberLastToolAndStyleKey = "rememberLastToolAndStyle"

    private var defaults = DefaultsSnapshot()
    private var window: NSWindow!
    private var canvas: CanvasView!

    // `setUp()`/`tearDown()` in their `async` form, not `setUpWithError()`/`tearDownWithError()`:
    // this class is `@MainActor` (the types under test are), and an override of the synchronous
    // XCTest hooks stays `nonisolated`, so every main-actor touch inside it is a Swift 6 warning.
    // The async overrides do pick up the class's isolation. XCTest still runs `tearDown` on every
    // exit path, including an assertion failure that aborts the test.
    override func setUp() async throws {
        continueAfterFailure = false

        // Must land before `CanvasView(image:backingScaleFactor:)` below — `currentTool` and
        // `currentStyle` are seeded once, in the initializer, from whatever this key already holds.
        defaults.set(Self.rememberLastToolAndStyleKey, false)

        let image = try makeFixtureImage(width: Self.fixtureWidth, height: Self.fixtureHeight)

        // `backingScaleFactor: 1.0` so view points and image pixels are the same numbers and the
        // drag coordinates below can be read at face value. The scale only affects the
        // point→pixel mapping (see `CanvasView`'s coordinate-space header); the history behaviour
        // under test is scale-independent.
        canvas = CanvasView(image: image, backingScaleFactor: 1.0)

        // `CanvasView.mouseDown` maps the event through `convert(_:from: nil)`, i.e. from *window*
        // coordinates — so the view needs a window for that conversion to be defined. A borderless
        // one, because its content view covers the entire frame and window points are then canvas
        // points with no title-bar offset to subtract.
        //
        // It is never ordered in and never made key: this suite must not put anything on screen,
        // and making a window key would promote the app out of `.accessory` and grow a Dock icon
        // for the length of the run (see `ActivationPolicy`).
        window = NSWindow(
            contentRect: CGRect(origin: .zero, size: canvas.frame.size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = canvas

        // Draw the undo-group boundaries by hand (see `drag(from:to:)`).
        //
        // `UndoManager` defaults to `groupsByEvent`, which folds every registration made during one
        // pass of the event loop into a single group. In the app that is exactly right — each drag
        // is its own event, so each committed stroke is its own undoable step. But the grouping is
        // driven by `NSApplication` dispatching events, and these tests hand events straight to the
        // view without going through it, so the automatic group is opened and then never closed:
        // two synthesized drags land in one group and a single undo wipes both. That is a property
        // of the harness, not of the canvas, and neither sleeping nor turning the run loop fixes it
        // (measured — there is no event for the grouping to end on).
        canvas.undoManager?.groupsByEvent = false
    }

    override func tearDown() async throws {
        window?.contentView = nil
        window = nil
        canvas = nil
        defaults.restore()
    }

    func testDragCommitsOneAnnotationThatUndoAndRedoMoveThrough() {
        XCTAssertEqual(annotationCount, 0, "A fresh canvas holds no annotations")
        XCTAssertFalse(canvas.canUndo, "Nothing to undo before the first stroke")

        drag(from: CGPoint(x: 20, y: 20), to: CGPoint(x: 180, y: 130))
        XCTAssertEqual(annotationCount, 1, "A drag should commit exactly one annotation")
        XCTAssertTrue(canvas.canUndo)

        canvas.performUndo()
        XCTAssertEqual(annotationCount, 0, "Undo should remove the stroke")
        XCTAssertTrue(canvas.canRedo)

        canvas.performRedo()
        XCTAssertEqual(annotationCount, 1, "Redo should restore the stroke")
    }

    /// Each committed stroke is its own undoable step, and the history unwinds in order — the
    /// property `CanvasView.setAnnotations` buys by registering a self-inverting snapshot swap per
    /// commit rather than one grouped edit.
    ///
    /// Two strokes, two undo steps — the property `CanvasView.setAnnotations` buys by registering a
    /// self-inverting snapshot swap per commit. See `setUp` for why the group boundaries between
    /// them have to be drawn by hand here.
    func testHistoryUnwindsAndRewindsStrokeByStroke() {
        drag(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 90, y: 70))
        drag(from: CGPoint(x: 100, y: 20), to: CGPoint(x: 200, y: 120))
        XCTAssertEqual(annotationCount, 2)

        canvas.performUndo()
        XCTAssertEqual(annotationCount, 1, "One undo removes one stroke, not the whole history")
        canvas.performUndo()
        XCTAssertEqual(annotationCount, 0)

        canvas.performRedo()
        XCTAssertEqual(annotationCount, 1)
        canvas.performRedo()
        XCTAssertEqual(annotationCount, 2)
    }

    /// Undo/redo past the ends of the history are documented no-ops, not errors — the toolbar and
    /// the main menu grey out on `canUndo`/`canRedo`, but the calls themselves have to stay safe
    /// because the key-equivalent path (`handleEditorKeyEquivalent`) does not consult either.
    func testUndoAndRedoAtTheBoundariesAreNoOps() {
        canvas.performUndo()
        XCTAssertEqual(annotationCount, 0)
        canvas.performRedo()
        XCTAssertEqual(annotationCount, 0)

        drag(from: CGPoint(x: 20, y: 20), to: CGPoint(x: 180, y: 130))
        canvas.performRedo()
        XCTAssertEqual(annotationCount, 1, "Redo with nothing undone changes nothing")
        XCTAssertFalse(canvas.canRedo)
    }

    /// A click with no real movement is not a stroke — `CanvasView.mouseUp` requires at least 2
    /// pixels of travel, so a stray click on the canvas must not leave an invisible zero-size shape
    /// in the history for the user to undo.
    ///
    /// Asserted as "nothing was committed, and undoing brings nothing back", not as `canUndo ==
    /// false`: the explicit grouping in `drag(from:to:)` opens a group eagerly and `UndoManager`
    /// keeps an empty one, so `canUndo` here answers a question about the harness. In the app the
    /// automatic group is only opened by the first registration, so a stray click leaves the undo
    /// stack genuinely untouched.
    func testStrayClickCommitsNothing() {
        drag(from: CGPoint(x: 50, y: 50), to: CGPoint(x: 50.5, y: 50.5))
        XCTAssertEqual(annotationCount, 0, "A click below the 2px threshold commits no annotation")

        canvas.performUndo()
        XCTAssertEqual(annotationCount, 0, "There is nothing for an undo to restore")
    }

    // MARK: - Undo with a caption still being typed

    /// Undo reached from anywhere other than the keyboard has to close a live typing session before
    /// it touches the history.
    ///
    /// The bug this pins: `TextSession.annotationsBefore` is captured when the field opens, and
    /// `commitTextSession()` puts that array back before registering its own step. Move the history
    /// while the field is still up and that captured array is stale — the eventual commit writes it
    /// over the undo, silently and with no history entry of its own, so the undone shape reappears
    /// and no further undo can remove it. The keyboard ⌘Z never got here (the field claims that
    /// chord while it is up), but the toolbar's Undo button and Screenshot ▸ Undo in the main menu
    /// both do.
    ///
    /// What the fix produces, and what is asserted below: the session is closed first, the caption
    /// is committed rather than discarded, and the press then undoes that commit — so the words are
    /// one Redo away rather than gone, and the shape drawn beforehand is untouched.
    func testUndoWhileACaptionIsBeingTypedCommitsItFirst() throws {
        canvas.currentTool = .rectangle
        drag(from: CGPoint(x: 20, y: 20), to: CGPoint(x: 120, y: 100))
        XCTAssertEqual(annotationCount, 1, "A shape to be the history's previous step")

        canvas.currentTool = .text
        let field = try openField(at: CGPoint(x: 60, y: 140))
        field.string = "Caption"

        // From here the automatic per-event grouping is what the app actually runs with, and this
        // one test needs it: `performUndo` both registers (the commit) and undoes, and those two
        // have to land in the same group for the press to spend itself on the caption the way it
        // does in the app. Hand-drawn boundaries cannot express that — `UndoManager.undo()` refuses
        // outright to run with a group left open by hand, which is the other half of why `setUp`
        // turns the automatic grouping off for the rest of the suite.
        //
        // Nothing may turn the run loop between these two lines — no `wait(for:)`, no expectation,
        // no `RunLoop.run(until:)`. `groupsByEvent = true` makes `UndoManager` open a group on the
        // next event-loop pass and close it at the end of that pass, so a single turn here would
        // close the group *before* `performUndo` registers the commit into it. The commit would then
        // be a group of its own, the press would undo only that, and every assertion below would
        // invert: the caption still on the canvas, the shape untouched, `canRedo` about the wrong
        // step. Keep them adjacent.
        canvas.undoManager?.groupsByEvent = true
        canvas.performUndo()

        XCTAssertTrue(canvas.subviews.compactMap { $0 as? CanvasTextEditor }.isEmpty,
                      "The field must be off the canvas before the history moves")
        XCTAssertEqual(annotationCount, 1, "The press spends itself on the caption it just committed")
        XCTAssertTrue(committedCaptions.isEmpty, "…which is therefore not on the picture right now")
        XCTAssertTrue(canvas.canRedo, "…but it is one Redo away, not lost")

        canvas.performRedo()
        XCTAssertEqual(annotationCount, 2, "Redo brings the committed caption back")
        XCTAssertEqual(committedCaptions.first?.string, "Caption",
                       "…with the words that were typed, not a stale or empty one")
    }

    /// The other half of the same contract: with no session open, `performUndo` is exactly what it
    /// was — committing nothing and registering nothing, so a plain shape still takes one press.
    func testUndoWithNoSessionOpenIsUnchanged() {
        canvas.currentTool = .rectangle
        drag(from: CGPoint(x: 20, y: 20), to: CGPoint(x: 120, y: 100))

        canvas.performUndo()
        XCTAssertEqual(annotationCount, 0, "One press, one shape removed — no extra step in the way")
    }

    // MARK: - Helpers

    /// Committed annotations, read the way the exporter reads them.
    private var annotationCount: Int { canvas.exportSnapshot.annotations.count }

    /// The committed captions among them, in z-order.
    private var committedCaptions: [TextAnnotation] {
        canvas.exportSnapshot.annotations.compactMap { $0 as? TextAnnotation }
    }

    /// A click with the text tool, and the field it opens — the same seam `CanvasTextEditorTests`
    /// and `TextAnnotationTests` drive a session through. Press and release land on the same point,
    /// which is below the drag threshold and so reads as "start typing here" rather than a move.
    private func openField(at point: CGPoint) throws -> CanvasTextEditor {
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: point))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: point))
        return try XCTUnwrap(canvas.subviews.compactMap { $0 as? CanvasTextEditor }.first,
                             "A click with the text tool should have opened a field")
    }

    /// A complete press-drag-release, delivered straight to the view's `NSResponder` methods.
    ///
    /// Calling the handlers directly rather than posting into the event queue is what keeps this a
    /// unit test: no run loop to pump, no cursor moved, nothing for the window server to arbitrate.
    /// The cost is that AppKit never draws an event boundary for the undo manager, which is what
    /// the explicit grouping below replaces. The intermediate `mouseDragged` matters — `mouseUp`
    /// alone would still commit, but a single drag step is what the live draft path actually sees.
    private func drag(from start: CGPoint, to end: CGPoint) {
        // One undo group per drag, standing in for the event boundary AppKit would supply (see
        // `setUp`). `defer` so it is balanced even if an assertion inside the handlers aborts.
        canvas.undoManager?.beginUndoGrouping()
        defer { canvas.undoManager?.endUndoGrouping() }
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: start))
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: end))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: end))
    }

    /// `location` is documented as being in the base coordinate system of `windowNumber`'s window,
    /// which is what `CanvasView` unwinds with `convert(_:from: nil)`.
    ///
    /// Force-unwrapped: `NSEvent.mouseEvent` only returns `nil` for a type that is not a mouse
    /// event, and all three call sites above pass a mouse type literal.
    private func mouseEvent(_ type: NSEvent.EventType, at point: CGPoint) -> NSEvent {
        NSEvent.mouseEvent(
            with: type,
            location: point,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: type == .leftMouseUp ? 0 : 1
        )!
    }
}
