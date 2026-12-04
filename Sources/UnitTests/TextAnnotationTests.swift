import AppKit
import XCTest

@testable import ShotSumo

/// The text tool (issue #197), in the two halves a machine can actually check: what a
/// `TextAnnotation` puts into a flattened image, and what a typing session does to the undo
/// history.
///
/// What is deliberately *not* here is anything about the field itself — that a caret blinks, that a
/// click lands between two characters, that the box is legible over a particular screenshot. Those
/// need a person at the keyboard, and asserting a proxy for them here would only build confidence
/// in the proxy. A manual editor check is where they belong.
@MainActor
final class TextAnnotationTests: XCTestCase {
    /// Big enough that a caption at the sizes below fits inside it with room to spare, small enough
    /// that flattening it a dozen times stays instant.
    private static let fixtureWidth = 400
    private static let fixtureHeight = 300

    private var window: NSWindow!
    private var canvas: CanvasView!
    private var base: CGImage!

    override func setUp() async throws {
        continueAfterFailure = false
        base = try makeFixtureImage(width: Self.fixtureWidth, height: Self.fixtureHeight)

        // `backingScaleFactor: 1.0` so view points and image pixels are the same numbers and the
        // click coordinates below can be read at face value — the same reasoning as
        // `CanvasHistoryTests`, and for the same reason: nothing under test here is scale-dependent.
        canvas = CanvasView(image: base, backingScaleFactor: 1.0)
        window = NSWindow(
            contentRect: CGRect(origin: .zero, size: canvas.frame.size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = canvas
        // Never ordered in and never made key: this suite must not put anything on screen, and a key
        // window would promote the app out of `.accessory` for the length of the run.

        // See `CanvasHistoryTests.setUp` for why the undo groups have to be drawn by hand: these
        // tests hand events straight to the view, so `NSApplication` never closes the automatic
        // per-event group and two gestures would collapse into one undo step.
        canvas.undoManager?.groupsByEvent = false
        canvas.currentTool = .text
    }

    override func tearDown() async throws {
        window?.contentView = nil
        window = nil
        canvas = nil
        base = nil
    }

    // MARK: - The annotation

    func testEmptyAndWhitespaceOnlyCaptionsCountAsEmpty() {
        XCTAssertTrue(TextAnnotation(origin: .zero, string: "").isEmpty)
        XCTAssertTrue(TextAnnotation(origin: .zero, string: "  \n\t ").isEmpty)
        XCTAssertFalse(TextAnnotation(origin: .zero, string: "x").isEmpty)
    }

    /// The block hangs *below* its origin: `origin` is the top-left corner in a bottom-left space,
    /// which is what lets the editing field and the committed annotation start at the same point.
    func testBoundsHangBelowTheOriginAndGrowWithTheText() {
        let origin = CGPoint(x: 100, y: 200)
        let oneLine = TextAnnotation(origin: origin, string: "Look here").pixelBounds
        let twoLines = TextAnnotation(origin: origin, string: "Look\nhere").pixelBounds

        XCTAssertLessThan(oneLine.minY, origin.y, "The block extends downward from its origin")
        XCTAssertGreaterThan(oneLine.maxY, origin.y - oneLine.height,
                             "…and the origin is at or near its top edge")
        XCTAssertGreaterThan(twoLines.height, oneLine.height,
                             "A second line makes the block taller")
        XCTAssertLessThan(twoLines.width, oneLine.width,
                          "…and narrower, the text having been broken rather than added to")
    }

    /// Font size is stored in image pixels, so a bigger size means a physically bigger block —
    /// the property the export depends on, since nothing rescales an annotation on the way out.
    func testBoundsScaleWithFontSize() {
        var small = AnnotationStyle.default
        small.fontSize = Theme.TextSize.small
        var large = AnnotationStyle.default
        large.fontSize = Theme.TextSize.large

        let smallBox = TextAnnotation(origin: .zero, string: "Caption", style: small).pixelBounds
        let largeBox = TextAnnotation(origin: .zero, string: "Caption", style: large).pixelBounds
        XCTAssertGreaterThan(largeBox.width, smallBox.width)
        XCTAssertGreaterThan(largeBox.height, smallBox.height)
    }

    /// An empty caption paints nothing, so a flatten that includes one must be pixel-identical to
    /// one that does not. This is the assertion behind "empty means removed": even if one ever
    /// reached the array, it could not mark the export.
    func testAnEmptyCaptionChangesNoPixels() throws {
        let flat = try XCTUnwrap(flatten(base: base, annotations: [
            TextAnnotation(origin: CGPoint(x: 40, y: 200), string: "   ")
        ]))
        XCTAssertEqual(changedPixelCount(in: flat), 0)
    }

    // MARK: - Flatten / export

    /// The export is a full-resolution recomposite, so a caption has to land in it at the base
    /// image's own pixel dimensions — not at a point size, and not resampled.
    func testCaptionFlattensAtTheCapturesNativePixelSize() throws {
        let flat = try XCTUnwrap(flatten(base: base, annotations: [
            TextAnnotation(origin: CGPoint(x: 40, y: 200), string: "Breaks after login")
        ]))
        XCTAssertEqual(flat.width, Self.fixtureWidth)
        XCTAssertEqual(flat.height, Self.fixtureHeight)
        XCTAssertGreaterThan(changedPixelCount(in: flat), 0, "The caption reached the flattened image")
    }

    /// The same words at a larger type size cover more of the capture. Together with
    /// `testBoundsScaleWithFontSize` this is what says the stored size is honoured all the way
    /// through the render path rather than only in the geometry.
    func testALargerFontSizeMarksMoreOfTheExport() throws {
        var small = AnnotationStyle.default
        small.fontSize = Theme.TextSize.small
        var large = AnnotationStyle.default
        large.fontSize = Theme.TextSize.large

        let origin = CGPoint(x: 30, y: 240)
        let smallFlat = try XCTUnwrap(flatten(base: base, annotations: [
            TextAnnotation(origin: origin, string: "Caption", style: small)
        ]))
        let largeFlat = try XCTUnwrap(flatten(base: base, annotations: [
            TextAnnotation(origin: origin, string: "Caption", style: large)
        ]))
        XCTAssertGreaterThan(changedPixelCount(in: largeFlat), changedPixelCount(in: smallFlat))
    }

    /// Legibility, as far as it can be asserted without eyes: a dark ink arrives with a light rim
    /// around it, so the flattened image holds both near-black and near-white pixels where the
    /// capture underneath was neither. Without the halo the second of those two counts is zero.
    func testDarkInkIsDrawnWithALightHalo() throws {
        var ink = AnnotationStyle.default
        ink.color = Theme.Annotation.inkCG // near-black, the darkest of the five
        let flat = try XCTUnwrap(flatten(base: base, annotations: [
            TextAnnotation(origin: CGPoint(x: 30, y: 240), string: "Look here", style: ink)
        ]))

        let pixels = rgba(of: flat)
        var dark = 0
        var light = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let r = pixels[index], g = pixels[index + 1], b = pixels[index + 2]
            if r < 60, g < 60, b < 60 { dark += 1 }
            if r > 230, g > 230, b > 230 { light += 1 }
        }
        XCTAssertGreaterThan(dark, 0, "The ink itself is in the export")
        XCTAssertGreaterThan(light, 0, "…and so is the halo that makes it readable")
    }

    // MARK: - Undo history

    func testTypingACaptionCommitsExactlyOneUndoableStep() {
        XCTAssertEqual(annotationCount, 0)

        type("Breaks after login", at: CGPoint(x: 60, y: 240))
        XCTAssertEqual(annotationCount, 1, "A finished caption is one annotation")
        XCTAssertEqual(committedText(at: 0)?.string, "Breaks after login")

        canvas.performUndo()
        XCTAssertEqual(annotationCount, 0, "…and one undo step, not one per keystroke")
        canvas.performRedo()
        XCTAssertEqual(annotationCount, 1)
    }

    /// A click that opens a field and a commit that finds nothing in it must leave the history
    /// exactly where it was — otherwise clicking around with the text tool selected would quietly
    /// fill the undo stack with invisible entries.
    func testAnEmptyCaptionCommitsNothing() {
        type("", at: CGPoint(x: 60, y: 240))
        XCTAssertEqual(annotationCount, 0)

        canvas.performUndo()
        XCTAssertEqual(annotationCount, 0, "There is nothing for an undo to bring back")
    }

    /// Re-opening a caption and adding to it replaces it in place: still one annotation, and still
    /// one undo step, which returns the *previous wording* rather than removing the caption.
    func testReEditingACaptionReplacesItInPlace() {
        type("Look", at: CGPoint(x: 60, y: 240))
        type(" here", at: CGPoint(x: 60, y: 240), appending: true)

        XCTAssertEqual(annotationCount, 1, "Editing a caption does not add a second one")
        XCTAssertEqual(committedText(at: 0)?.string, "Look here")

        canvas.performUndo()
        XCTAssertEqual(committedText(at: 0)?.string, "Look", "Undo returns the previous wording")
    }

    /// Clearing a caption's text is how it is deleted — the same gesture that created it, run in
    /// reverse, rather than a separate delete affordance to discover.
    func testClearingACaptionRemovesIt() {
        type("Temporary", at: CGPoint(x: 60, y: 240))
        XCTAssertEqual(annotationCount, 1)

        type("", at: CGPoint(x: 60, y: 240))
        XCTAssertEqual(annotationCount, 0, "An emptied caption is removed, not stored blank")

        canvas.performUndo()
        XCTAssertEqual(committedText(at: 0)?.string, "Temporary", "…and the removal is undoable")
    }

    /// Esc throws the session away and leaves the history untouched — including, as here, when the
    /// session was a re-edit, whose caption was lifted out of the array while the field was up.
    func testCancellingARe_editRestoresTheCaptionWithoutAHistoryStep() {
        type("Original", at: CGPoint(x: 60, y: 240))

        press(at: CGPoint(x: 60, y: 240))
        let field = openField()
        field?.string = "Replaced"
        field?.cancelOperation(nil)

        XCTAssertEqual(annotationCount, 1)
        XCTAssertEqual(committedText(at: 0)?.string, "Original", "Esc discards what was typed")

        canvas.performUndo()
        XCTAssertEqual(annotationCount, 0, "One undo, and it removes the original caption — the "
                       + "cancelled session registered nothing of its own")
    }

    /// Dragging a caption moves it as a single history step, however many mouse events the drag
    /// took.
    func testDraggingACaptionMovesItInOneStep() throws {
        let origin = CGPoint(x: 60, y: 240)
        type("Move me", at: origin)
        let before = try XCTUnwrap(committedText(at: 0))

        canvas.undoManager?.beginUndoGrouping()
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: origin))
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: CGPoint(x: 120, y: 200)))
        canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, at: CGPoint(x: 160, y: 180)))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: CGPoint(x: 160, y: 180)))
        canvas.undoManager?.endUndoGrouping()

        let after = try XCTUnwrap(committedText(at: 0))
        XCTAssertEqual(annotationCount, 1, "A move does not add an annotation")
        XCTAssertEqual(after.origin.x, before.origin.x + 100, accuracy: 0.001)
        XCTAssertEqual(after.origin.y, before.origin.y - 60, accuracy: 0.001)
        XCTAssertEqual(after.string, before.string)

        canvas.performUndo()
        let undone = try XCTUnwrap(committedText(at: 0))
        XCTAssertEqual(undone.origin.x, before.origin.x, accuracy: 0.001,
                       "One undo puts it back where it started, not one per mouse event")
    }

    /// Switching away from the text tool is not a retraction: the words are already on the picture
    /// as far as the user is concerned, so leaving commits rather than discards.
    func testSwitchingToolsCommitsWhatWasBeingTyped() {
        press(at: CGPoint(x: 60, y: 240))
        openField()?.string = "Half-typed"

        canvas.undoManager?.beginUndoGrouping()
        canvas.currentTool = .rectangle
        canvas.undoManager?.endUndoGrouping()

        XCTAssertEqual(annotationCount, 1)
        XCTAssertEqual(committedText(at: 0)?.string, "Half-typed")
    }

    // MARK: - Style (issue #246)

    /// Reopening a caption must not repaint it in whatever colour/size the toolbar currently
    /// holds: it starts from its own committed style, not the toolbar's. The next two tests cover
    /// what happens once the field actually is open.
    func testReEditingKeepsTheOriginalStyleWhenTheToolbarDiffers() throws {
        var original = AnnotationStyle.default
        original.color = Theme.Annotation.inkCG
        original.fontSize = Theme.TextSize.small
        canvas.currentStyle = original
        type("Look", at: CGPoint(x: 60, y: 240))

        // The toolbar moves on to a different look before the caption is reopened — that must not
        // leak into the re-edit.
        var different = AnnotationStyle.default
        different.color = Theme.Annotation.blueCG
        different.fontSize = Theme.TextSize.large
        canvas.currentStyle = different

        // Wrapped by hand for the same reason `type()` does it — see `CanvasHistoryTests.setUp`:
        // with `groupsByEvent` off, `commitTextSession()`'s undo registration needs an open group.
        canvas.undoManager?.beginUndoGrouping()
        press(at: CGPoint(x: 60, y: 240))
        openField()?.string = "Look here"
        canvas.commitTextSession()
        canvas.undoManager?.endUndoGrouping()

        let committed = try XCTUnwrap(committedText(at: 0))
        XCTAssertEqual(committed.string, "Look here")
        XCTAssertEqual(committed.color, original.color,
                       "Re-editing must not repaint the caption in the toolbar's current colour")
        XCTAssertEqual(committed.fontSize, original.fontSize,
                       "…nor resize it to the toolbar's current size")
    }

    /// The toolbar still edits a caption live while it is open (unchanged by this fix): a
    /// colour/size picked mid-re-edit commits the *new* style, not the one the caption was
    /// reopened with.
    func testChangingTheToolbarMidReEditCommitsTheNewStyle() throws {
        var original = AnnotationStyle.default
        original.color = Theme.Annotation.inkCG
        canvas.currentStyle = original
        type("Look", at: CGPoint(x: 60, y: 240))

        // See the previous test for why this needs its own undo group.
        canvas.undoManager?.beginUndoGrouping()
        press(at: CGPoint(x: 60, y: 240))
        openField()?.string = "Look here"

        var changed = AnnotationStyle.default
        changed.color = Theme.Annotation.blueCG
        changed.fontSize = Theme.TextSize.large
        canvas.currentStyle = changed

        canvas.commitTextSession()
        canvas.undoManager?.endUndoGrouping()

        let committed = try XCTUnwrap(committedText(at: 0))
        XCTAssertEqual(committed.color, changed.color,
                       "A colour picked while the field is open applies to the caption being edited")
        XCTAssertEqual(committed.fontSize, changed.fontSize)
    }

    /// A brand-new caption has no prior style to inherit, so it starts from the toolbar exactly as
    /// it did before this fix.
    func testANewCaptionUsesTheCurrentToolbarStyle() throws {
        var style = AnnotationStyle.default
        style.color = Theme.Annotation.blueCG
        style.fontSize = Theme.TextSize.large
        canvas.currentStyle = style

        type("Fresh", at: CGPoint(x: 60, y: 240))

        let committed = try XCTUnwrap(committedText(at: 0))
        XCTAssertEqual(committed.color, style.color)
        XCTAssertEqual(committed.fontSize, style.fontSize)
    }

    // MARK: - The tool itself

    /// `.text` is the one tool a drag does not build an annotation for, and it says so rather than
    /// manufacturing an empty one a stray caller could commit.
    func testTheTextToolBuildsNothingFromADrag() {
        XCTAssertFalse(Tool.text.isDragTool)
        XCTAssertNil(Tool.text.makeAnnotation(
            from: .zero, to: CGPoint(x: 50, y: 50), style: .default, stepNumber: 1, spotlightBorder: true
        ))
        for tool in Tool.allCases where tool != .text {
            XCTAssertTrue(tool.isDragTool, "\(tool.title) is drawn by dragging")
            XCTAssertNotNil(tool.makeAnnotation(
                from: .zero, to: CGPoint(x: 50, y: 50), style: .default, stepNumber: 1, spotlightBorder: true
            ))
        }
    }

    /// The two size ladders share one selected index (see `EditorToolbar`), which only works while
    /// they are the same length.
    func testTheStrokeAndTextSizeLaddersLineUp() {
        XCTAssertEqual(Theme.Stroke.all.count, Theme.TextSize.all.count)
    }

    // MARK: - Helpers

    private var annotationCount: Int { canvas.exportSnapshot.annotations.count }

    private func committedText(at index: Int) -> TextAnnotation? {
        let annotations = canvas.exportSnapshot.annotations
        guard annotations.indices.contains(index) else { return nil }
        return annotations[index] as? TextAnnotation
    }

    /// The live editing field, found the way the canvas installs it — as a subview of itself.
    @discardableResult
    private func openField() -> CanvasTextEditor? {
        canvas.subviews.compactMap { $0 as? CanvasTextEditor }.first
    }

    /// A click with the text tool: press and release at the same point, which is what opens a field
    /// (below the drag threshold, so it is a click and not a move).
    private func press(at point: CGPoint) {
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: point))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: point))
    }

    /// Click, put `text` in the field, commit — one caption, start to finish.
    ///
    /// Assigning `string` rather than synthesizing key events on purpose: what is under test is what
    /// the *canvas* does with the result, and a real keystroke would only add AppKit's input
    /// handling to the surface. `appending` keeps whatever was already there, which is how a
    /// re-edit is exercised.
    private func type(_ text: String, at point: CGPoint, appending: Bool = false) {
        canvas.undoManager?.beginUndoGrouping()
        defer { canvas.undoManager?.endUndoGrouping() }
        press(at: point)
        guard let field = openField() else {
            XCTFail("A click with the text tool should have opened a field")
            return
        }
        field.string = appending ? field.string + text : text
        canvas.commitTextSession()
    }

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

    // MARK: - Pixel readback

    /// How many pixels of `image` differ from the flat fixture colour — i.e. how much of the export
    /// an annotation actually marked. The fixture is a single solid fill, so "differs from the
    /// first pixel" is an exact test with no tolerance to tune.
    private func changedPixelCount(in image: CGImage) -> Int {
        let pixels = rgba(of: image)
        guard pixels.count >= 4 else { return 0 }
        let background = Array(pixels[0..<4])
        var changed = 0
        for index in stride(from: 0, to: pixels.count, by: 4)
        where Array(pixels[index..<(index + 4)]) != background {
            changed += 1
        }
        return changed
    }

    /// Straight 8-bit RGBA bytes. Redrawn into a context we own rather than read out of the image's
    /// own data provider, because a `CGImage`'s backing layout (row padding, component order,
    /// premultiplication) is whatever produced it — this pins all three.
    private func rgba(of image: CGImage) -> [UInt8] {
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }
}
