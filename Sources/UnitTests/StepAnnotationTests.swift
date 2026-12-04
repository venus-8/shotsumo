import AppKit
import XCTest

@testable import ShotSumo

/// The step badge tool (issue #264): the annotation's own geometry/numbering contract, `Tool`'s
/// click-to-place wiring, and — the regression this whole pair of tools exists to guard against —
/// that `Tool`'s persisted raw values never move once shipped.
@MainActor
final class StepAnnotationTests: XCTestCase {
    /// `SettingsStore.lastUsedTool` persists `Tool.rawValue` across launches (issue #203). Inserting
    /// a case anywhere but the end silently reassigns every later case's stored meaning — a returning
    /// user's remembered tool would open as a DIFFERENT tool with no error anywhere. `.spotlight` and
    /// `.step` were appended after `.blur` for exactly this reason; this test pins every value so a
    /// future reordering fails loudly here instead of silently in the field.
    func testToolRawValuesAreStableForPersistedIndices() {
        XCTAssertEqual(Tool.rectangle.rawValue, 0)
        XCTAssertEqual(Tool.ellipse.rawValue, 1)
        XCTAssertEqual(Tool.arrow.rawValue, 2)
        XCTAssertEqual(Tool.text.rawValue, 3)
        XCTAssertEqual(Tool.blur.rawValue, 4)
        XCTAssertEqual(Tool.spotlight.rawValue, 5)
        XCTAssertEqual(Tool.step.rawValue, 6)
    }

    // MARK: - Tool wiring

    func testPlacesOnClickIsTrueOnlyForStep() {
        for tool in Tool.allCases {
            XCTAssertEqual(tool.placesOnClick, tool == .step, "\(tool.title)")
        }
    }

    /// The badge follows the cursor while the mouse is down and lands where it is released — its
    /// centre is always the CURRENT point, never the press origin.
    func testMakeAnnotationCentresTheBadgeOnEndIgnoringStart() throws {
        let start = CGPoint(x: 10, y: 10)
        let end = CGPoint(x: 90, y: 40)
        let annotation = try XCTUnwrap(
            Tool.step.makeAnnotation(
                from: start, to: end, style: .default, stepNumber: 3, spotlightBorder: true
            ) as? StepAnnotation
        )
        XCTAssertEqual(annotation.center, end)
        XCTAssertEqual(annotation.number, 3)
    }

    /// Shift has nothing to constrain for a badge (no shape, just a placement point).
    func testConstrainedEndIsUnchangedForStep() {
        let start = CGPoint(x: 0, y: 0)
        let end = CGPoint(x: 37, y: 91)
        XCTAssertEqual(Tool.step.constrainedEnd(from: start, to: end), end)
    }

    // MARK: - Geometry

    /// The radius (and therefore the whole badge) scales with `AnnotationStyle.stepSize` — the step
    /// tool's OWN size control (issue #277) — checked as the exact relationship `StepAnnotation`
    /// derives it by (`radius = size * 4.5`, `pixelBounds` a further `size` of slack on each side),
    /// not merely "bigger is bigger", so a future change to the formula is caught here too.
    func testPixelBoundsScaleWithStepSize() {
        for stepSize in Theme.Stroke.all {
            var style = AnnotationStyle.default
            style.stepSize = stepSize
            let badge = StepAnnotation(center: .zero, number: 1, style: style)
            XCTAssertEqual(badge.pixelBounds.width, stepSize * 11, accuracy: 0.001)
            XCTAssertEqual(badge.pixelBounds.height, stepSize * 11, accuracy: 0.001)
        }
    }

    /// The regression issue #277 (remaining half) exists to fix, pinned so it cannot silently come
    /// back: changing `lineWidth` — the shape tools' stroke width — must NOT move the badge at all.
    /// Before this fix, `StepAnnotation` read its radius straight off `lineWidth`, so picking a
    /// thick rectangle stroke and then placing a step badge produced a badge sized for the
    /// rectangle, not for whatever the step tool's own control was last set to.
    func testLineWidthNoLongerAffectsTheBadge() {
        var style = AnnotationStyle.default
        style.stepSize = Theme.Stroke.medium
        let atThinLineWidth = { () -> CGRect in
            style.lineWidth = Theme.Stroke.thin
            return StepAnnotation(center: .zero, number: 1, style: style).pixelBounds
        }()
        let atThickLineWidth = { () -> CGRect in
            style.lineWidth = Theme.Stroke.thick
            return StepAnnotation(center: .zero, number: 1, style: style).pixelBounds
        }()
        XCTAssertEqual(atThinLineWidth, atThickLineWidth, "lineWidth must not change the badge once stepSize is decoupled")
    }

    /// `pixelBounds` is centred on `center` regardless of size.
    func testPixelBoundsIsCenteredOnCenter() {
        let center = CGPoint(x: 120, y: 80)
        let badge = StepAnnotation(center: center, number: 1, style: .default)
        XCTAssertEqual(badge.pixelBounds.midX, center.x, accuracy: 0.001)
        XCTAssertEqual(badge.pixelBounds.midY, center.y, accuracy: 0.001)
    }

    /// `contains(_:)` is a plain point-in-circle test against `radius` (issue #276 — the ⌥-click
    /// deletion hit test relies on exactly this) — checked just inside, exactly on, and just outside
    /// the boundary, not merely "somewhere near the centre is inside".
    func testContainsIsTrueInsideRadiusAndFalseOutside() {
        var style = AnnotationStyle.default
        style.stepSize = Theme.Stroke.medium
        let center = CGPoint(x: 50, y: 50)
        let badge = StepAnnotation(center: center, number: 1, style: style)
        let radius = style.stepSize * 4.5 // StepAnnotation.radius, mirrored — see its own doc comment

        XCTAssertTrue(badge.contains(center), "Dead centre is always inside")
        XCTAssertTrue(badge.contains(CGPoint(x: center.x + radius - 1, y: center.y)), "Just inside the edge")
        XCTAssertTrue(badge.contains(CGPoint(x: center.x + radius, y: center.y)), "Exactly on the edge counts as inside (<=)")
        XCTAssertFalse(badge.contains(CGPoint(x: center.x + radius + 1, y: center.y)), "Just outside the edge")
    }

    // MARK: - Numbering, through the canvas

    /// Fixture pixel size — small, since nothing here is ever put on screen.
    private static let fixtureWidth = 240
    private static let fixtureHeight = 160

    private var window: NSWindow!
    private var canvas: CanvasView!

    override func setUp() async throws {
        continueAfterFailure = false
        let image = try makeFixtureImage(width: Self.fixtureWidth, height: Self.fixtureHeight)
        canvas = CanvasView(image: image, backingScaleFactor: 1.0)
        window = NSWindow(
            contentRect: CGRect(origin: .zero, size: canvas.frame.size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = canvas
        // See `CanvasHistoryTests.setUp` for why this suite draws undo-group boundaries by hand.
        canvas.undoManager?.groupsByEvent = false
        canvas.currentTool = .step
    }

    override func tearDown() async throws {
        window?.contentView = nil
        window = nil
        canvas = nil
    }

    /// First click is 1, next is 2, and so on — the whole of issue #264's auto-increment ask —
    /// through a single click each, below `CanvasView`'s drag threshold, which `placesOnClick`
    /// exists to let through anyway.
    func testStepNumbersIncrementAsBadgesArePlaced() {
        click(at: CGPoint(x: 20, y: 20))
        click(at: CGPoint(x: 60, y: 60))
        click(at: CGPoint(x: 100, y: 100))

        XCTAssertEqual(committedSteps.map(\.number), [1, 2, 3])
    }

    /// Undo removes the last badge and the counter goes back with it, with no counter state of its
    /// own anywhere — the next placement reads the same number the undone one had, straight off
    /// how many `StepAnnotation`s are left in the array.
    func testUndoGivesTheNumberBackWithNoCounterStateOfItsOwn() {
        click(at: CGPoint(x: 20, y: 20))
        click(at: CGPoint(x: 60, y: 60))
        click(at: CGPoint(x: 100, y: 100))
        XCTAssertEqual(committedSteps.map(\.number), [1, 2, 3])

        canvas.performUndo()
        XCTAssertEqual(committedSteps.map(\.number), [1, 2])

        click(at: CGPoint(x: 140, y: 140))
        XCTAssertEqual(committedSteps.map(\.number), [1, 2, 3], "The undone 3 is placed again, not a 4")
    }

    // MARK: - Deletion (issue #276, option C)

    /// ⌥-click on a badge removes it, and every badge that followed it is renumbered sequentially
    /// in array order — the "consequence nobody expects" the issue calls out. The middle of three is
    /// removed on purpose: it is the case where a gap would otherwise open (1, _, 3), not the edge
    /// case where nothing after it needs renumbering.
    func testOptionClickOnABadgeRemovesItAndRenumbersTheRest() {
        click(at: CGPoint(x: 20, y: 20))
        click(at: CGPoint(x: 60, y: 60))
        click(at: CGPoint(x: 100, y: 100))
        XCTAssertEqual(committedSteps.map(\.number), [1, 2, 3])

        optionClick(at: CGPoint(x: 60, y: 60))

        XCTAssertEqual(committedSteps.map(\.center), [CGPoint(x: 20, y: 20), CGPoint(x: 100, y: 100)],
                       "The hit badge is gone; the other two keep their positions and array order")
        XCTAssertEqual(committedSteps.map(\.number), [1, 2],
                       "The former #3 closes up to #2, not left as a gapped 1, 3")
    }

    /// The removal and the renumbering are ONE undoable snapshot (`CanvasView.setAnnotations`), not
    /// two — a single ⌘Z must restore both the deleted badge and the numbering it displaced, exactly
    /// as the issue's "Done when" clause asks.
    func testUndoRestoresBothTheDeletedBadgeAndItsOldNumbering() {
        click(at: CGPoint(x: 20, y: 20))
        click(at: CGPoint(x: 60, y: 60))
        click(at: CGPoint(x: 100, y: 100))

        optionClick(at: CGPoint(x: 60, y: 60))
        XCTAssertEqual(committedSteps.map(\.number), [1, 2])

        canvas.performUndo()
        XCTAssertEqual(committedSteps.map(\.center), [CGPoint(x: 20, y: 20), CGPoint(x: 60, y: 60), CGPoint(x: 100, y: 100)])
        XCTAssertEqual(committedSteps.map(\.number), [1, 2, 3], "One undo restores the badge AND its original number")
    }

    /// A plain click (no ⌥) on top of an existing badge is unaffected by this feature — it still
    /// places a brand-new badge there, exactly as it always has. This pins the modifier as the only
    /// thing that changes meaning; hitting an existing badge is not itself special.
    func testPlainClickOnABadgeStillPlacesANewOneInsteadOfDeleting() {
        click(at: CGPoint(x: 60, y: 60))
        XCTAssertEqual(committedSteps.map(\.number), [1])

        click(at: CGPoint(x: 60, y: 60))
        XCTAssertEqual(committedSteps.count, 2, "A second, plain click on the same spot adds a badge rather than removing one")
    }

    /// ⌥-click that lands on empty canvas (no badge under the cursor) does nothing — scoped to
    /// actually hitting a badge, per the issue's option C; it must not fall through to placing one.
    func testOptionClickMissingABadgeDoesNothing() {
        click(at: CGPoint(x: 20, y: 20))
        XCTAssertEqual(committedSteps.map(\.number), [1])

        optionClick(at: CGPoint(x: 200, y: 140)) // far outside the badge's radius
        XCTAssertEqual(committedSteps.map(\.number), [1], "Neither a deletion nor a new placement happened")
    }

    // MARK: - Legibility (contrast rim)

    /// The rim's whole reason to exist: a badge painted in the SAME colour as the element it lands
    /// on must still show an edge. Filling a base image entirely in the badge's own colour is the
    /// worst case a real screenshot can produce, and it is exactly what a rendered preview turned
    /// up (a red badge on a red UI element nearly vanishing) — see `StepAnnotation`'s doc comment.
    ///
    /// Without the rim this fails outright: the plate is a flat fill of the same colour as the
    /// base, so every pixel from the plate's centre out to its edge reads as one indistinguishable
    /// colour. With the rim, a ring of pixels right at the plate's edge is stroked in the
    /// numeral's contrasting colour instead, and this test reads exactly that ring.
    func testContrastRimSeparatesTheBadgeFromASameColouredBackground() throws {
        let plateColor = Theme.Annotation.redCG
        var style = AnnotationStyle.default
        style.color = plateColor
        style.stepSize = Theme.Stroke.medium

        let width = 200
        let height = 200
        let base = try XCTUnwrap(makeSolidImage(color: plateColor, width: width, height: height))
        let center = CGPoint(x: 100, y: 100)
        let badge = StepAnnotation(center: center, number: 1, style: style)
        let flat = try XCTUnwrap(flatten(base: base, annotations: [badge]))

        let radius = style.stepSize * 4.5 // StepAnnotation.radius, mirrored — see its own doc comment
        let plateColorAtRest = try XCTUnwrap(pixelColor(of: base, at: CGPoint(x: 2, y: 2)))

        // Four cardinal points sit exactly `radius` from `center` — dead centre of the rim's own
        // centred stroke, so each is full rim coverage with no antialiasing blend to allow for
        // (same reasoning `SpotlightAnnotationTests` uses for its own edge probes).
        let ringPoints = [
            CGPoint(x: center.x + radius, y: center.y),
            CGPoint(x: center.x - radius, y: center.y),
            CGPoint(x: center.x, y: center.y + radius),
            CGPoint(x: center.x, y: center.y - radius),
        ]
        for point in ringPoints {
            let ringColor = try XCTUnwrap(pixelColor(of: flat, at: point))
            XCTAssertNotEqual(ringColor, plateColorAtRest,
                              "Rim pixel at \(point) should differ from the same-coloured plate/background")
        }
    }

    // MARK: - Helpers

    private var committedSteps: [StepAnnotation] {
        canvas.exportSnapshot.annotations.compactMap { $0 as? StepAnnotation }
    }

    /// A single click, press and release at the same point — below `CanvasView`'s 2px drag
    /// threshold, which only `.step`'s `placesOnClick` lets commit an annotation anyway.
    private func click(at point: CGPoint) {
        canvas.undoManager?.beginUndoGrouping()
        defer { canvas.undoManager?.endUndoGrouping() }
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: point))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: point))
    }

    /// An ⌥-click (issue #276, option C) — the whole gesture is consumed by `mouseDown` (see
    /// `CanvasView.mouseDown(with:)`), which never sets `dragStart`, so the matching `mouseUp` is
    /// sent for realism but is already a no-op by the time it arrives.
    private func optionClick(at point: CGPoint) {
        canvas.undoManager?.beginUndoGrouping()
        defer { canvas.undoManager?.endUndoGrouping() }
        canvas.mouseDown(with: mouseEvent(.leftMouseDown, at: point, modifierFlags: .option))
        canvas.mouseUp(with: mouseEvent(.leftMouseUp, at: point, modifierFlags: .option))
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: CGPoint, modifierFlags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(
            with: type,
            location: point,
            modifierFlags: modifierFlags,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: type == .leftMouseUp ? 0 : 1
        )!
    }

    // MARK: - Pixel readback

    /// A base image filled entirely with `color` — `TestSupport.makeFixtureImage` only ever builds
    /// the fixed teal fixture, and the rim test needs the base to be the badge's OWN colour.
    private func makeSolidImage(color: CGColor, width: Int, height: Int) -> CGImage? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(color)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    /// The pixel at image-pixel-space `point` (bottom-left origin, same space `StepAnnotation`
    /// stores geometry in). Same top-left flip and single-pixel redraw `SpotlightAnnotationTests`
    /// uses for its own `pixelColor(of:at:)` — duplicated here rather than shared, since both are
    /// file-private helpers with no third caller yet to justify promoting one.
    private func pixelColor(of image: CGImage, at point: CGPoint) -> PixelColor? {
        let topLeft = CGRect(x: point.x, y: CGFloat(image.height) - point.y - 1, width: 1, height: 1)
        guard let cropped = image.cropping(to: topLeft) else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        var ok = false
        pixel.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(
                data: buffer.baseAddress,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return }
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            ok = true
        }
        guard ok else { return nil }
        return PixelColor(r: pixel[0], g: pixel[1], b: pixel[2], a: pixel[3])
    }
}

/// Plain 8-bit RGBA, `Equatable` so a whole pixel can be compared in one assertion.
private struct PixelColor: Equatable {
    let r: UInt8
    let g: UInt8
    let b: UInt8
    let a: UInt8
}
