import AppKit
import XCTest

@testable import ShotSumo

/// The live text field (`CanvasTextEditor`), and specifically the one thing about it a machine
/// *can* judge: whether what it paints while a caption is being typed is what the committed
/// caption will look like (issue #210).
///
/// `TextAnnotationTests` covers the committed annotation and the undo history and deliberately
/// stays away from the field. This suite is the other half — the field's own drawing attributes,
/// its geometry, and a rendering comparison against the flattened export. It stops where a manual
/// editor check starts: that a caret blinks, that a click lands between two characters, that a
/// particular screenshot reads well underneath.
@MainActor
final class CanvasTextEditorTests: XCTestCase {
    /// Same fixture dimensions as `TextAnnotationTests`, for the same reasons.
    private static let fixtureWidth = 400
    private static let fixtureHeight = 300

    /// Long enough to have ascenders, descenders and round bowls in it, so the ink/halo counts
    /// below are not measuring one letterform's quirks.
    private static let proofText = "Breaks after login"

    /// Where the fixture PNGs and the measured numbers are left for a human to look at. The suite
    /// is hosted *inside* the sandboxed app, so this resolves to the app container's own temporary
    /// directory — the one place a test in this process can write without an entitlement.
    private static let proofDirectoryName = "text-legibility-proof"

    // This suite is hosted inside the real app (see `TestSupport`'s file doc), so `CanvasView`'s
    // `currentStyle` seeds from `SettingsStore.lastUsedTextSize` (among others) whenever
    // `rememberLastToolAndStyle` is on, which is the default — issue #287.
    // `testThePointSizeIsTheCaptionSizeConvertedOutOfImagePixels` below relies on the caption
    // opening at the fixed `Theme.TextSize.medium` default, which only holds when nothing was
    // remembered. Every other test in this file sets `canvas.currentStyle` explicitly before
    // touching it, so this key is the one real gap. Pinning `rememberLastToolAndStyle` off is the
    // narrower fix than pinning `lastUsedTextSize` (and the other three `lastUsed*` keys) one by
    // one: `CanvasView`'s init already falls back to `.default` for `currentStyle` — and to
    // `.rectangle` for `currentTool`, harmless here since `setUp` below overrides it to `.text`
    // anyway — when the toggle is off.
    private static let rememberLastToolAndStyleKey = "rememberLastToolAndStyle"

    private var defaults = DefaultsSnapshot()
    private var window: NSWindow!
    private var canvas: CanvasView!
    private var base: CGImage!

    override func setUp() async throws {
        continueAfterFailure = false

        // Must land before `CanvasView(image:backingScaleFactor:)` below (and before the `retina`
        // one built mid-test in `testThePointSizeIsTheCaptionSizeConvertedOutOfImagePixels`) —
        // `currentStyle` is seeded once, in the initializer, from whatever this key already holds.
        defaults.set(Self.rememberLastToolAndStyleKey, false)

        base = try makeFixtureImage(width: Self.fixtureWidth, height: Self.fixtureHeight)
        // `backingScaleFactor: 1.0` so one view point is one image pixel: the field's point size
        // and the annotation's pixel size are then the same number, which is what lets the two
        // renderings below be compared without rescaling either.
        canvas = CanvasView(image: base, backingScaleFactor: 1.0)
        window = NSWindow(
            contentRect: CGRect(origin: .zero, size: canvas.frame.size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = canvas
        // Never ordered in and never made key — same rule as the other suites: `make test` must
        // put nothing on screen and must not promote the app out of `.accessory`.
        canvas.undoManager?.groupsByEvent = false
        canvas.currentTool = .text
    }

    override func tearDown() async throws {
        window?.contentView = nil
        window = nil
        canvas = nil
        base = nil
        defaults.restore()
    }

    // MARK: - The mechanism

    /// The regression itself. A `.strokeWidth` attribute is Core Graphics' *fill then stroke* text
    /// mode: it paints the halo **over** the ink, and at 16 % of the point size the rim is wider
    /// than a bold stem, so the caption previews as a washed-out outline. The halo is a drawing
    /// pass now (`HaloLayoutManager`), so neither the typing attributes nor anything already in the
    /// storage may ask for that mode again.
    func testTheFieldNeverAsksForTheFillThenStrokeTextMode() throws {
        let field = try openField(at: CGPoint(x: 40, y: 240))

        XCTAssertNil(field.typingAttributes[.strokeWidth],
                     "A stroke width on the text attributes is the halo-over-the-ink bug")
        XCTAssertNil(field.typingAttributes[.strokeColor])

        field.string = Self.proofText
        field.apply(style: canvas.currentStyle, pointsPerPixel: 1.0)

        let storage = try XCTUnwrap(field.textStorage)
        XCTAssertGreaterThan(storage.length, 0)
        storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attributes, range, _ in
            XCTAssertNil(attributes[.strokeWidth], "…including on text already typed (\(range))")
            XCTAssertNil(attributes[.strokeColor])
        }
    }

    /// The ink itself reaches the field unchanged: a washed-out preview was the symptom, and a
    /// preview in the wrong colour would be the same class of bug by another route.
    func testTheFieldIsSetInTheInkTheCaptionWillCommitIn() throws {
        var style = AnnotationStyle.default
        style.color = Theme.Annotation.blueCG
        canvas.currentStyle = style

        let field = try openField(at: CGPoint(x: 40, y: 240))
        let ink = try XCTUnwrap(field.typingAttributes[.foregroundColor] as? NSColor)
        XCTAssertEqual(rgb(of: ink.cgColor), rgb(of: Theme.Annotation.blueCG))
        XCTAssertEqual(rgb(of: field.insertionPointColor.cgColor), rgb(of: Theme.Annotation.blueCG),
                       "…and so is the caret, which is the other thing you have to be able to see")
    }

    /// One halo rule for the whole app: `TextAnnotation` owns it and the field asks it, so the rim
    /// cannot change colour at the moment of commit. Dark inks take the light rim, light inks the
    /// near-black one — four of the five palette colours fall on the first side, amber on the
    /// second.
    func testTheHaloColourRuleSplitsLightInkFromDarkInk() {
        for dark in [Theme.Annotation.redCG, Theme.Annotation.blueCG,
                     Theme.Annotation.greenCG, Theme.Annotation.inkCG] {
            XCTAssertEqual(rgb(of: TextAnnotation.haloColor(forInk: dark)),
                           rgb(of: Theme.Annotation.textHaloLightCG))
        }
        XCTAssertEqual(rgb(of: TextAnnotation.haloColor(forInk: Theme.Annotation.amberCG)),
                       rgb(of: Theme.Annotation.textHaloDarkCG))

        // The two extremes, so the threshold is pinned rather than only sampled at palette values.
        let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        XCTAssertEqual(rgb(of: TextAnnotation.haloColor(forInk: white)),
                       rgb(of: Theme.Annotation.textHaloDarkCG))
        XCTAssertEqual(rgb(of: TextAnnotation.haloColor(forInk: black)),
                       rgb(of: Theme.Annotation.textHaloLightCG))
    }

    /// Halo thickness is a fraction of the type size, whatever unit that size is in — image pixels
    /// for the annotation, view points for the field. One function, so the two can only ever agree.
    func testHaloThicknessIsAFractionOfTheTypeSize() {
        XCTAssertEqual(TextAnnotation.haloWidth(forTypeSize: 100),
                       AnnotationStyle.textHaloRatio * 100, accuracy: 0.0001)
        XCTAssertGreaterThan(TextAnnotation.haloWidth(forTypeSize: Theme.TextSize.large),
                             TextAnnotation.haloWidth(forTypeSize: Theme.TextSize.small))
    }

    // MARK: - Size and place

    /// `AnnotationStyle.fontSize` is in image pixels, the field lives in view points, and the
    /// factor between them is one over the capture's backing scale. On a retina capture — every
    /// capture, in practice — a 44-pixel caption is therefore a 22-point field.
    func testThePointSizeIsTheCaptionSizeConvertedOutOfImagePixels() throws {
        XCTAssertEqual(try openField(at: CGPoint(x: 40, y: 240)).pointSize,
                       Theme.TextSize.medium, accuracy: 0.001,
                       "At 1× the two units are the same number")

        // A second canvas rather than reconfiguring the first: backing scale is fixed at init.
        let retina = CanvasView(image: base, backingScaleFactor: 2.0)
        let retinaWindow = NSWindow(
            contentRect: CGRect(origin: .zero, size: retina.frame.size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        retinaWindow.contentView = retina
        retina.undoManager?.groupsByEvent = false
        retina.currentTool = .text

        // Half the fixture's point size, the canvas being half as wide in points as it is in pixels.
        let field = try openField(on: retina, in: retinaWindow, at: CGPoint(x: 20, y: 120))
        XCTAssertEqual(field.pointSize, Theme.TextSize.medium / 2, accuracy: 0.001)
        retinaWindow.contentView = nil
    }

    /// The text starts exactly on the anchor; the frame starts half a halo width outside it. That
    /// inset is what stops the view's own bounds clipping the rim off the first glyph and the
    /// ascenders, and `resizeToFit()` subtracts it again so the glyphs do not move.
    func testTheFrameHoldsHalfAHaloOutsideTheText() throws {
        let field = try openField(at: CGPoint(x: 40, y: 240))
        // Half a halo, rounded up to a whole point — `NSTextView` truncates a fractional inset on
        // its way to `textContainerOrigin`, which would then disagree with the anchor maths.
        let expected = (TextAnnotation.haloWidth(forTypeSize: field.pointSize) / 2).rounded(.up)

        XCTAssertGreaterThanOrEqual(expected, TextAnnotation.haloWidth(forTypeSize: field.pointSize) / 2,
                                    "The padding never leaves the rim less room than it needs")
        XCTAssertEqual(field.textContainerInset.width, expected, accuracy: 0.001)
        XCTAssertEqual(field.textContainerInset.height, expected, accuracy: 0.001)
        XCTAssertEqual(field.textContainerOrigin.x, expected, accuracy: 0.001,
                       "The container really does start at the inset — the anchor maths assumes it")
        XCTAssertEqual(field.textContainerOrigin.y, expected, accuracy: 0.001)
    }

    /// The box grows with what is typed and grows *downward and rightward* from the corner the user
    /// clicked, which is also the corner `TextAnnotation.origin` names. A field stuck at its empty
    /// width, or one that drifted off the anchor as it grew, is the same complaint as an unreadable
    /// one: you cannot tell where the caption is going.
    func testTheFieldGrowsWithTheTextAndKeepsItsAnchoredCorner() throws {
        let anchor = CGPoint(x: 40, y: 240)
        let field = try openField(at: anchor)

        var frames: [(label: String, frame: NSRect)] = [("empty", field.frame)]

        // Typed rather than assigned: `insertText` is the path a keystroke takes, so this also
        // asserts that `didChangeText` → `resizeToFit()` is wired and the frame is not a keystroke
        // behind the text.
        field.insertText("Breaks", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(field.string, "Breaks", "insertText is the typing path this test needs")
        frames.append(("one word", field.frame))

        field.insertText(" after login", replacementRange: NSRange(location: 6, length: 0))
        frames.append(("one line", field.frame))

        field.insertText("\nand on retry", replacementRange: NSRange(location: 18, length: 0))
        frames.append(("two lines", field.frame))

        let oneWord = frames[1].frame
        let oneLine = frames[2].frame
        let twoLines = frames[3].frame

        XCTAssertGreaterThan(oneLine.width, oneWord.width, "A longer line is a wider box")
        XCTAssertGreaterThan(oneLine.width, frames[0].frame.width,
                             "…and it has outgrown the empty field's minimum width")
        XCTAssertGreaterThan(twoLines.height, oneLine.height, "A second line is a taller box")
        XCTAssertEqual(twoLines.height, oneLine.height * 2, accuracy: oneLine.height * 0.35,
                       "…roughly twice as tall, not some unrelated size")

        for (label, frame) in frames {
            XCTAssertEqual(frame.minX + field.textContainerInset.width, anchor.x, accuracy: 0.01,
                           "\(label): the text's left edge stays on the anchor")
            XCTAssertEqual(frame.maxY - field.textContainerInset.height, anchor.y, accuracy: 0.01,
                           "\(label): and its top edge does too — the canvas is unflipped, so "
                           + "growing downward means recomputing the origin from a fixed top")
        }
    }

    // MARK: - Rendering proof

    /// A green attribute test is not evidence that a caption is legible, so this renders both: what
    /// the field paints while the caption is being typed, and what the flattened export paints once
    /// it is committed. Both are composited over the fixture's own flat colour, so one counting rule
    /// covers the pair.
    ///
    /// What is asserted is the *proportion of ink to rim*, not a pixel-exact match: the field lays
    /// its glyphs out through `NSLayoutManager` and the export through `CTLine`, so their
    /// antialiasing will never agree to the byte. The proportion is what the bug destroyed — with
    /// the halo painted over the ink there is almost no ink left, because half the rim is wider
    /// than a bold stem at every size the tool offers.
    ///
    /// Both bitmaps and the measured numbers are written out for a human to look at; see
    /// `proofDirectory()`.
    func testThePreviewReadsAsTheCommittedCaptionDoes() throws {
        var style = AnnotationStyle.default
        style.color = Theme.Annotation.redCG // the colour the report was written about
        style.fontSize = Theme.TextSize.medium
        canvas.currentStyle = style

        let anchor = CGPoint(x: 30, y: 250)
        let field = try openField(at: anchor)
        field.insertText(Self.proofText, replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(field.string, Self.proofText)

        let preview = try XCTUnwrap(render(field), "The field rendered to a bitmap")

        // The undo group has to be drawn by hand — `groupsByEvent` is off for this suite, so
        // nothing closes one automatically (same as `TextAnnotationTests`).
        canvas.undoManager?.beginUndoGrouping()
        canvas.commitTextSession()
        canvas.undoManager?.endUndoGrouping()
        let annotations = canvas.exportSnapshot.annotations
        XCTAssertEqual(annotations.count, 1, "The caption committed")
        let flat = try XCTUnwrap(flatten(base: base, annotations: annotations))

        // The preview arrives with a transparent background; the flatten arrives on the fixture's
        // teal. Compositing the first over the same teal is what makes the two counts comparable.
        let previewOnFixture = try XCTUnwrap(composite(preview))

        let previewCounts = counts(in: previewOnFixture, ink: style.color)
        let flatCounts = counts(in: flat, ink: style.color)

        XCTAssertGreaterThan(previewCounts.ink, 0, "The preview has true ink in it, not just rim")
        XCTAssertGreaterThan(previewCounts.halo, 0, "…and a rim around it")
        XCTAssertGreaterThan(flatCounts.ink, 0)
        XCTAssertGreaterThan(flatCounts.halo, 0)

        let previewRatio = Double(previewCounts.ink) / Double(previewCounts.halo)
        let flatRatio = Double(flatCounts.ink) / Double(flatCounts.halo)

        // The two layout engines' idea of how wide the same string is, which is the other way the
        // preview and the export could disagree: `NSLayoutManager` typesets the field, `CTLine`
        // typesets the annotation.
        let committed = try XCTUnwrap(annotations.first as? TextAnnotation)
        let previewTextWidth = field.frame.width - field.textContainerInset.width * 2
        let committedTextWidth = committed.hitBounds.width
            - TextAnnotation.haloWidth(forTypeSize: committed.fontSize) * 2

        try writeProof(
            preview: previewOnFixture,
            committed: flat,
            report: """
            issue #210 — live text field vs committed caption
            text            "\(Self.proofText)"
            ink             \(hex(style.color))
            point size      \(field.pointSize) pt (fontSize \(style.fontSize) px @ 1 px/pt)
            halo width      \(TextAnnotation.haloWidth(forTypeSize: field.pointSize)) pt
            field frame     \(field.frame)
            preview bitmap  \(previewOnFixture.width)x\(previewOnFixture.height)
            preview ink     \(previewCounts.ink)
            preview halo    \(previewCounts.halo)
            preview ratio   \(previewRatio)
            preview text w  \(previewTextWidth)  (NSLayoutManager)
            export bitmap   \(flat.width)x\(flat.height)
            export ink      \(flatCounts.ink)
            export halo     \(flatCounts.halo)
            export ratio    \(flatRatio)
            export text w   \(committedTextWidth)  (CTLine)
            """
        )

        XCTAssertEqual(previewTextWidth, committedTextWidth, accuracy: 0.5,
                       "Both engines typeset the caption to the same width, so it does not jump "
                       + "or resize at the moment of commit")
        XCTAssertEqual(Double(previewCounts.halo), Double(flatCounts.halo),
                       accuracy: Double(flatCounts.halo) * 0.1,
                       "Both rims are the same glyph outlines stroked to the same width, so they "
                       + "cover the same pixels — this is the assertion the bug fails outright, "
                       + "the fill-then-stroke route having put the rim on top of the ink")
        XCTAssertEqual(Double(previewCounts.ink), Double(flatCounts.ink),
                       accuracy: Double(flatCounts.ink) * 0.35,
                       "…and the ink is the same letterform at the same weight. Loosely, and "
                       + "deliberately: AppKit rasterizes glyphs through the text engine and the "
                       + "export fills their outlines, and the two blend an antialiased edge "
                       + "differently — at this type size the edge is a real share of a stem, so "
                       + "a saturated-pixel count cannot be made to agree exactly. Measured 4977 "
                       + "against 3951 with the halo under the ink, and 0 rim pixels with it on "
                       + "top.")
        XCTAssertEqual(previewRatio, flatRatio, accuracy: max(flatRatio, 0.1) * 0.5,
                       "The proportion of ink to rim survives the round trip")
    }

    // MARK: - Lifetime

    /// Whether a committed field is actually let go of, and — when it is not — which side of the
    /// boundary is holding it (issue #241, found by `MemorySoakTests.testTextSessionChurn`).
    ///
    /// These two are written as **differential** tests, and deliberately not as "the field must
    /// deallocate". `NSTextView` does not deallocate the instant its last reference goes: AppKit
    /// keeps the most recently built one alive for about half a second and reclaims it only after
    /// the run loop has been idle that long. Measured on macOS 26, eight text views built 0.3 s
    /// apart: the six older ones are reclaimed and the newest two are still alive; built 0.1 s
    /// apart, none of the eight is *ever* reclaimed, and no amount of later pumping, instantiating
    /// or dismantling brings them back. That floor is identical for a bare `NSTextView(frame:)` and
    /// for `CanvasTextEditor`, so an absolute assertion here would be measuring AppKit's
    /// reclamation lag rather than anything this repo controls.
    ///
    /// What this repo can be held to is that its own field is **no worse than the bare control** —
    /// that nothing in `CanvasTextEditor`'s hand-built TextKit stack, its private `typingUndo`
    /// manager, or `CanvasView`'s session bookkeeping adds a reference of its own. A failure is
    /// therefore reported only when the field outlives the wait *and* a bare `NSTextView` given the
    /// same treatment did not.

    /// How long to let the run loop turn while waiting for a reclamation. Comfortably more than the
    /// ~0.5 s AppKit takes, so a pass is not a race, and short enough that `make test` stays quick —
    /// both tests return as soon as the reference is nil, so the budget is only ever spent on a
    /// genuine failure.
    private static let reclaimBudget: TimeInterval = 3

    /// Turns the run loop until `isSettled()` holds or the budget is spent, and reports how long
    /// that took so a failure message can say whether the wait was a whole budget or a moment.
    ///
    /// `run(mode:before:)` rather than `run(until:)` — it blocks on the run loop for real, which is
    /// what lets AppKit's deferred work happen at all.
    private func drain(until isSettled: () -> Bool) -> TimeInterval {
        let started = Date()
        let deadline = started.addingTimeInterval(Self.reclaimBudget)
        while Date() < deadline, !isSettled() {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return -started.timeIntervalSinceNow
    }

    /// A bare `NSTextView` built, typed into and dropped the same way — the control both assertions
    /// are read against. If this one is not reclaimed either, the platform's floor is what moved.
    private func bareControlIsReclaimed() -> Bool {
        weak var control: NSTextView?
        autoreleasepool {
            let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 90, height: 20))
            view.allowsUndo = true
            view.insertText(Self.proofText, replacementRange: NSRange(location: 0, length: 0))
            control = view
        }
        _ = drain { control == nil }
        return control == nil
    }

    /// The field on its own: built, styled, typed into, dropped. None of `CanvasView` is involved,
    /// so a failure here is `CanvasTextEditor`'s own — the `NSTextStorage` it retains by hand, the
    /// `HaloLayoutManager` under it, or `typingUndo` holding the typing-undo objects that hold the
    /// view back.
    func testTheFieldIsReclaimedOnceNothingReferencesIt() {
        weak var field: CanvasTextEditor?
        autoreleasepool {
            let editor = CanvasTextEditor(anchorTopLeft: NSPoint(x: 20, y: 200))
            editor.apply(style: canvas.currentStyle, pointsPerPixel: 1.0)
            editor.insertText(Self.proofText, replacementRange: NSRange(location: 0, length: 0))
            field = editor
        }
        let waited = drain { field == nil }
        guard field != nil else { return }
        XCTAssertFalse(
            bareControlIsReclaimed(),
            """
            The field outlived \(String(format: "%.1f", waited))s of run loop while a bare NSTextView \
            built and typed into the same way was reclaimed — so something in CanvasTextEditor holds \
            it: the retained NSTextStorage, the HaloLayoutManager, or `typingUndo`.
            """
        )
    }

    /// A whole session driven the way a click and keystrokes drive it — the field added as a
    /// subview, made first responder, typed into and committed. A failure here that the test above
    /// does not also show is `CanvasView`'s session bookkeeping: `TextSession` outliving its commit,
    /// `onCancel` capturing strongly, or `closeTextSession()` leaving the field as the window's
    /// first responder after `removeFromSuperview()`.
    func testACommittedSessionLeavesNothingHoldingTheField() throws {
        weak var field: CanvasTextEditor?
        try autoreleasepool {
            // The group AppKit would have opened for the real event: `setUp` turns
            // `groupsByEvent` off, and the commit registers an undo step, which `UndoManager`
            // refuses outside a group. Same reason `CanvasHistoryTests` and the soak do it.
            canvas.undoManager?.beginUndoGrouping()
            let editor = try openField(at: CGPoint(x: 60, y: 200))
            editor.insertText(Self.proofText, replacementRange: NSRange(location: 0, length: 0))
            field = editor
            canvas.commitTextSession()
            canvas.undoManager?.endUndoGrouping()
        }
        XCTAssertTrue(
            canvas.subviews.compactMap { $0 as? CanvasTextEditor }.isEmpty,
            "The commit must take the field off the canvas"
        )
        XCTAssertFalse(
            window.firstResponder === field,
            "The window must not still call a removed field its first responder — a first responder "
                + "is retained by its window, so that alone would keep every committed field alive"
        )
        let waited = drain { field == nil }
        guard field != nil else { return }
        XCTAssertFalse(
            bareControlIsReclaimed(),
            """
            The committed field outlived \(String(format: "%.1f", waited))s of run loop while a bare \
            NSTextView was reclaimed — CanvasView's session is holding it past commitTextSession().
            """
        )
    }

    // MARK: - Helpers

    /// A click with the text tool opens a field; this is that click plus the field it opened.
    @discardableResult
    private func openField(
        on canvas: CanvasView? = nil,
        in window: NSWindow? = nil,
        at point: CGPoint
    ) throws -> CanvasTextEditor {
        let target = canvas ?? self.canvas!
        let host = window ?? self.window!
        target.mouseDown(with: mouseEvent(.leftMouseDown, at: point, in: host))
        target.mouseUp(with: mouseEvent(.leftMouseUp, at: point, in: host))
        return try XCTUnwrap(target.subviews.compactMap { $0 as? CanvasTextEditor }.first,
                             "A click with the text tool should have opened a field")
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow) -> NSEvent {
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

    /// What the field actually paints, captured the way AppKit itself would draw it into an offscreen
    /// destination. The layer's accent border is a layer property rather than something `draw(_:)`
    /// puts down, so it does not land in here — which suits the counting below.
    private func render(_ field: CanvasTextEditor) -> CGImage? {
        let bounds = field.bounds
        // One bitmap pixel per view point — deliberately *not*
        // `bitmapImageRepForCachingDisplay(in:)`, which follows the screen's backing scale and so
        // renders the preview at 2× while the fixture export is at 1×. Two rasterizations at
        // different densities differ in how much of a thin rim survives antialiasing, which would
        // put a difference into the comparison below that has nothing to do with the halo.
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(bounds.width.rounded(.up)),
            pixelsHigh: Int(bounds.height.rounded(.up)),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = bounds.size
        field.cacheDisplay(in: bounds, to: rep)
        return rep.cgImage
    }

    /// `image` drawn over the fixture's flat colour, so the result can be counted by exactly the
    /// rule the flattened export is counted by.
    private func composite(_ image: CGImage) -> CGImage? {
        guard let ctx = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(CGColor(red: 0.0, green: 0.6, blue: 0.65, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    /// How many pixels of `image` are the caption's ink, and how many are its halo — matched
    /// against the two exact colours rather than a luminance band, so antialiased edges count as
    /// neither and cannot pad either number.
    private func counts(in image: CGImage, ink: CGColor) -> (ink: Int, halo: Int) {
        let target = rgb(of: ink)
        let rim = rgb(of: TextAnnotation.haloColor(forInk: ink))
        let pixels = rgba(of: image)
        var inkCount = 0
        var haloCount = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let sample = [Int(pixels[index]), Int(pixels[index + 1]), Int(pixels[index + 2])]
            if near(sample, target) { inkCount += 1 }
            if near(sample, rim) { haloCount += 1 }
        }
        return (inkCount, haloCount)
    }

    /// ±10 per channel: enough to absorb the difference between two rasterizers' idea of a fully
    /// covered pixel, far too little to let an antialiased edge in.
    private func near(_ a: [Int], _ b: [Int]) -> Bool {
        zip(a, b).allSatisfy { abs($0 - $1) <= 10 }
    }

    /// 8-bit sRGB triple, as an array rather than a tuple so `XCTAssertEqual` will take it.
    private func rgb(of color: CGColor) -> [Int] {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let srgb = color.converted(to: space, intent: .defaultIntent, options: nil),
              let parts = srgb.components, parts.count >= 3
        else { return [-1, -1, -1] }
        return parts.prefix(3).map { Int(($0 * 255).rounded()) }
    }

    private func hex(_ color: CGColor) -> String {
        let parts = rgb(of: color)
        return String(format: "#%02X%02X%02X", parts[0], parts[1], parts[2])
    }

    /// Straight 8-bit RGBA bytes, redrawn into a context we own — same reasoning as
    /// `TextAnnotationTests.rgba(of:)`: a `CGImage`'s own backing layout is whatever produced it.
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

    // MARK: - Proof artefacts

    /// The two bitmaps and the numbers behind the assertion, left on disk for a person to look at.
    /// Best-effort: a suite that could not write a PNG has still tested what it tested, so a
    /// failure here is reported and not fatal.
    private func writeProof(preview: CGImage, committed: CGImage, report: String) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(Self.proofDirectoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        write(preview, to: directory.appendingPathComponent("preview-live-field.png"))
        write(committed, to: directory.appendingPathComponent("committed-export.png"))
        try? Data(report.utf8).write(to: directory.appendingPathComponent("measurements.txt"))
        // Printed as well as written: the path depends on the app container, so it is not something
        // a reader of this file can work out for themselves.
        print("[#210] rendering proof written to \(directory.path)")
    }

    private func write(_ image: CGImage, to url: URL) {
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: url)
    }
}
