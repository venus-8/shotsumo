import AppKit

/// The editor canvas: draws the base capture crisply at native resolution with an annotation
/// overlay on top, and handles drag-to-draw with a live rubber-band preview.
///
/// This view is the *document view* of an enclosing `NSScrollView`. Zoom (magnification) is
/// applied entirely by that scroll view — this view knows nothing about it. It is a fixed-size
/// document whose frame equals the image's **natural point size** (image pixels / backing scale),
/// so at magnification 1.0 the image renders 1:1 ("100%").
///
/// Coordinate spaces (be explicit — there are exactly two):
///   • **view points**  — what the user drags in: this view's own (unmagnified) coordinate space,
///     bottom-left origin. The scroll view's magnification transform sits *outside* this space, so
///     everything here — bounds, mouse events, drawing — is at magnification 1.0.
///   • **image pixels**  — what we store & export (bottom-left origin, 1 unit == 1 pixel).
/// All annotation geometry is stored in image-pixel space. Geometry conversion happens in exactly
/// three helpers: `toImage(_:)` at the mouse-event boundary (point → pixel), the CTM set up in
/// `draw(_:)` (pixel → point) for the overlay, and `toView(_:)` (pixel → point) for the one thing
/// that is neither drawn nor dragged — framing the text-editing field, which is a real subview and
/// so has to be positioned in points. This is what makes export resolution-independent:
/// an annotation drawn over a given pixel on screen lands over that same pixel in the PNG, at any
/// zoom — because `convert(_:from:)` unwinds the scroll view's magnification before we ever map to
/// pixels, so `toImage` always sees unmagnified document points.
///
/// `invalidationRect(for:)` also maps pixels → points, but it is deliberately NOT part of that
/// contract: its result only ever reaches `setNeedsDisplay(_:)`, never a drawn coordinate. Drawing
/// still goes exclusively through the CTM above, so the pixel-perfect invariant is untouched.
final class CanvasView: NSView {
    private let baseImage: CGImage
    /// The image's natural point size (image pixels / backing scale) — this view's fixed size.
    private let pointSize: CGSize
    /// Pixels per design point for the display this view is presented on — converts image pixels to
    /// this view's point size (see `init`).
    private let backingScale: CGFloat
    private var annotations: [Annotation] = []
    private var draft: Annotation?
    private var dragStart: CGPoint? // image-pixel space

    /// The caption currently being typed, if any. See the "Text tool" section below.
    private var textSession: TextSession?
    /// Where a text-tool press landed, image-pixel space — the origin of both a move and a
    /// click-to-edit, which are only told apart on mouse-up.
    private var textPressStart: CGPoint?
    /// The committed caption that press grabbed, if it landed on one.
    private var grabbedText: GrabbedText?

    /// Starts on the tool last used in any editor, or `.rectangle` when nothing is remembered yet or
    /// the user turned that off (issue #203) — `SettingsStore.lastUsedTool` already resolves both
    /// cases to `.rectangle`, so this is a plain read guarded by the toggle. A property initializer
    /// runs once per `CanvasView`, i.e. once per opened window, which is exactly "restore on window
    /// open" rather than "restore once at app launch".
    ///
    /// Goes through `EditorToolbar.resolveRememberedTool` (issue #344, step 5) rather than reading
    /// `SettingsStore.lastUsedTool` bare, same as `EditorToolbar`'s own `selectedTool` — this is the
    /// property that actually decides what a drag draws, so if only the toolbar's own selection
    /// fell back to `.rectangle` for a locked stored tool, the canvas would still draw with the
    /// locked one until the next toolbar click resynced it. One function, shared, so the two can
    /// never disagree about the fallback.
    ///
    /// This initializer is not the only writer any more (issues #349, #350): the toolbar's own
    /// `onTool` callback and the UITest bridge (`uitestSelectTool`) always did keep this in sync
    /// with a *manual* selection, but nothing replayed the fallback above when *access itself*
    /// changed after the window opened — a tool that became locked kept drawing, and a tool
    /// downgraded before the verdict arrived stayed downgraded. `EditorWindowController.accessDidChange`
    /// now writes here too, straight from `EditorToolbar.refreshAccessChrome()`'s revalidated
    /// result, so this property can never disagree with the toolbar's own selection chrome.
    var currentTool: Tool = SettingsStore.rememberLastToolAndStyle
        ? EditorToolbar.resolveRememberedTool(SettingsStore.lastUsedTool)
        : .rectangle {
        didSet {
            // Leaving the text tool finishes whatever is being typed rather than abandoning it: as
            // far as the user is concerned the words are already on the picture, and reaching for
            // the next tool is not a retraction.
            if currentTool != .text { commitTextSession() }
        }
    }

    /// Style applied to subsequently drawn vector shapes (blur ignores colour/stroke).
    ///
    /// Starts from the last used colour, stroke width, caption size and badge size (issue #203), or
    /// the historical fixed red @ 6px / medium-caption / medium-badge look when nothing is remembered
    /// yet or the user turned that off — same once-per-window-open timing as `currentTool` above.
    /// `fontSize`, `lineWidth` and `stepSize` are restored from **three independent** stored values
    /// as of issue #277 (`lastUsedTextSize` / `lastUsedSizeIndex` / `lastUsedStepSizeIndex`) — the
    /// text and step tools used to share `lineWidth`'s index with the shape tools
    /// (`EditorToolbar.makeSizeItem`'s old shared-index design), which is exactly the coupling #277
    /// named as a defect: switching tools used to change another tool's remembered choice too. #280
    /// split text out first; this split step out the same way.
    var currentStyle: AnnotationStyle = {
        guard SettingsStore.rememberLastToolAndStyle else { return .default }
        let colorIndex = SettingsStore.lastUsedColorIndex
        let sizeIndex = SettingsStore.lastUsedSizeIndex
        let stepSizeIndex = SettingsStore.lastUsedStepSizeIndex
        return AnnotationStyle(
            color: Theme.Annotation.cgColor(Theme.Annotation.all[colorIndex]),
            lineWidth: Theme.Stroke.all[sizeIndex],
            fontSize: SettingsStore.lastUsedTextSize,
            stepSize: Theme.Stroke.all[stepSizeIndex]
        )
    }() {
        didSet {
            // A colour or size picked while a caption is being typed applies to that caption, not
            // only to the next one — the field is the preview, so it has to follow the choice. The
            // session's own `style` has to move with it too (not just the field it drives), or a
            // colour change mid-edit would repaint the preview but still commit the *original*
            // seeded style once the field closes (issue #246).
            textSession?.style = currentStyle
            textSession?.field.apply(style: currentStyle, pointsPerPixel: pointsPerPixel)
        }
    }

    /// Triggered by ⌘C / ⌘S key equivalents; the controller performs the actual export.
    var onRequestCopy: (() -> Void)?
    var onRequestSave: (() -> Void)?

    /// Zoom key equivalents (⌘+ / ⌘- / ⌘0); the controller drives the scroll view's magnification.
    var onZoomIn: (() -> Void)?
    var onZoomOut: (() -> Void)?
    var onZoomFit: (() -> Void)?

    /// Fired whenever the undo history moves — a shape committed, undone, or redone, i.e. exactly
    /// when `canUndo` / `canRedo` can change. Edit ▸ Undo / Redo in the main menu bar are enabled
    /// from a cached copy of that state (`EditorCommandState`), and a cache needs telling.
    var onHistoryChange: (() -> Void)?

    /// The annotation history. Bounded rather than unlimited — `levelsOfUndo` defaults to 0, which
    /// means "no limit" — and the bound is about memory, not about how much undo a user deserves.
    ///
    /// Every step here is a whole-array snapshot (`setAnnotations`), and a `BlurAnnotation` sitting
    /// in one of those arrays keeps its `MosaicCache` alive: a full-size pixelated `CGImage` of the
    /// redacted region, megabytes on a 5K capture. With no ceiling, a long editing session pins
    /// every mosaic it ever produced, including the ones the user undid away and moved on from. A
    /// hundred steps is far more than anyone unwinds by hand and puts a roof on that growth.
    ///
    /// Residual cost, deliberately not chased further: a mosaic still lives until the snapshot
    /// holding it falls off the end of the history, so undoing a redaction does not free it there
    /// and then. Freeing it eagerly would mean diffing the live array against every snapshot on
    /// each edit to find the boxes nothing references any more — bookkeeping that is easy to get
    /// subtly wrong, since the same box is shared by design with an in-flight background export
    /// (see `MosaicCache`) — for a saving this ceiling already caps.
    private let undo: UndoManager = {
        let manager = UndoManager()
        manager.levelsOfUndo = 100
        return manager
    }()

    /// - Parameter backingScaleFactor: screen scale used to convert image pixels → points, i.e. a
    ///   purely presentational number — this view's point size and its drawing CTM, nothing that
    ///   reaches an exported file (`exportSnapshot` carries pixels only, and the DPI stamp comes
    ///   from the controller's own `backingScale`). So the controller passes the **host** screen's
    ///   scale, not the captured display's: it is what makes "100%" one image pixel per device pixel
    ///   on the display the window opened on. Defaults to 2.0 (retina) if unknown.
    init(image: CGImage, backingScaleFactor: CGFloat = 2.0) {
        self.baseImage = image
        let scale = backingScaleFactor > 0 ? backingScaleFactor : 2.0
        self.backingScale = scale
        self.pointSize = CGSize(width: CGFloat(image.width) / scale,
                                height: CGFloat(image.height) / scale)
        super.init(frame: NSRect(origin: .zero, size: pointSize))
        wantsLayer = true
        // Exposed for XCUITest: stable identifier + annotation count as accessibility value
        // (see `accessibilityValue()`). Additive — no visual change.
        setAccessibilityElement(true)
        setAccessibilityIdentifier("editor.canvas")
        setAccessibilityLabel("Canvas")
        setAccessibilityRole(.image)
    }

    /// Annotation count as a string so XCUITest can assert draws/undo/redo without a bespoke
    /// IPC channel. Re-read on every accessibility query; `setAnnotations` also posts a value-
    /// changed notification so waiters wake promptly.
    override func accessibilityValue() -> Any? {
        String(annotations.count)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Fixed document size so the scroll view's documentView has a definite intrinsic size; at
    /// magnification 1.0 this renders the image at its natural point size.
    override var intrinsicContentSize: NSSize { pointSize }

    override var isFlipped: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var undoManager: UndoManager? { undo }

    // MARK: - Coordinate mapping (the single source of truth)

    /// Rect (view points) the base image is drawn into. The document's frame is sized to the
    /// image's exact point size, so its aspect ratio already matches the image — no aspect-fit
    /// centering is needed and the image simply fills `bounds`.
    ///
    /// Pixel-perfect invariant: with `imageRect == bounds` and `bounds.width == image.width / backing`,
    /// `pointsPerPixel == 1 / backing`, a constant. `toImage` therefore maps any document point to
    /// the correct image pixel independently of the scroll view's magnification (which lives outside
    /// this coordinate space and is unwound by `convert(_:from:)` before mapping) — so an annotation
    /// drawn over a screen pixel lands over that same image pixel in the export at any zoom.
    private var imageRect: CGRect { bounds }

    /// Points per pixel (identical on both axes: the document's frame is the image scaled by the
    /// single backing factor, so this is a constant 1 / backing).
    private var pointsPerPixel: CGFloat {
        imageRect.width / CGFloat(baseImage.width)
    }

    /// view point → image pixel.
    private func toImage(_ p: CGPoint) -> CGPoint {
        let r = imageRect
        let s = pointsPerPixel
        guard s > 0 else { return .zero }
        return CGPoint(x: (p.x - r.minX) / s, y: (p.y - r.minY) / s)
    }

    /// image pixel → view point. The exact inverse of `toImage(_:)`, and used for exactly one thing:
    /// framing the text-editing field, which is a real subview and therefore lives in points rather
    /// than being drawn through the CTM like every other annotation (see the type doc).
    private func toView(_ p: CGPoint) -> CGPoint {
        let r = imageRect
        let s = pointsPerPixel
        return CGPoint(x: r.minX + p.x * s, y: r.minY + p.y * s)
    }

    /// Region (view points, clipped to `bounds`) that must be repainted for `annotation` to appear
    /// or disappear correctly — its `pixelBounds` mapped through the same `imageRect` /
    /// `pointsPerPixel` primitives the drawing CTM uses, plus a point of slack for the antialiasing
    /// fringe. **Invalidation only** — never a source of drawn geometry (see the type doc).
    ///
    /// `pixelBounds` is deliberately generous, so this is always at least as large as what the
    /// annotation paints; a too-small rect would leave trails behind a growing draft.
    private func invalidationRect(for annotation: Annotation) -> CGRect {
        let p = annotation.pixelBounds
        let r = imageRect
        let s = pointsPerPixel
        guard s > 0, !p.isNull, !p.isInfinite else { return bounds }
        let inView = CGRect(x: r.minX + p.minX * s,
                            y: r.minY + p.minY * s,
                            width: p.width * s,
                            height: p.height * s)
        return inView.insetBy(dx: -1, dy: -1).intersection(bounds)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let r = imageRect

        // AppKit has already clipped the context to `dirtyRect`, so during a drag (which invalidates
        // only the draft's band — see `setDraft`) this blit rasterizes just that band instead of the
        // whole 5K base image, while still sampling the *full* image for interpolation. The clipped
        // output is therefore pixel-identical to a full redraw.
        ctx.interpolationQuality = .high
        ctx.draw(baseImage, in: r)

        // Map image-pixel geometry into view points, then run the SAME render path as export.
        // Setting the CTM here (rather than converting each shape) means a pixel-space line
        // width is scaled to points automatically, matching the exported stroke exactly.
        ctx.saveGState()
        ctx.translateBy(x: r.minX, y: r.minY)
        ctx.scaleBy(x: pointsPerPixel, y: pointsPerPixel)
        // Skip annotations that cannot touch the invalidated band — during a drag that is every
        // committed shape except the ones under the draft. Filtering preserves array order, so
        // z-order is unchanged, and a partially overlapping shape is still drawn in full (the
        // context clip trims it), so the result matches a full redraw exactly.
        //
        // Committed annotations and the live draft go through ONE render call, not two. A blur
        // draft needs that to preview blurred at all (its geometry alone can't draw — it needs the
        // base image), and a spotlight draft needs it for correctness: `AnnotationRenderer.render`
        // paints its dim as a single collective pass before anything else, so two separate calls
        // would each paint their own dim layer and double-dark whatever the draft's hole doesn't
        // already cover. One call, one dim pass, whether or not a draft is live.
        let affected = annotations.filter { invalidationRect(for: $0).intersects(dirtyRect) }
        var toRender = affected
        if let draft, invalidationRect(for: draft).intersects(dirtyRect) {
            toRender.append(draft)
        }
        AnnotationRenderer.render(toRender, in: ctx, base: baseImage)

        ctx.restoreGState()

        drawImageEdge(in: ctx)
    }

    /// Hairline traced just inside the image's own edge, against the checkerboard backdrop behind
    /// the scroll view (`CheckerboardBackdropView`, installed by `EditorWindowController` — issue
    /// #175). Without it the eye can't tell where the picture stops and the surround begins, which
    /// matters a lot more once #173 lets a small capture open in a window with real empty space
    /// around it.
    ///
    /// `Theme.Color.line` is the same border token this window already uses for the zoom badge —
    /// theme-aware, so the line stays quiet in dark mode instead of glaring.
    ///
    /// Backing-scale corrected the same way `SelectionOverlay.strokeBorder(around:in:)` is: a
    /// hairline is 1 *physical* pixel, not 1 point — a bare 1pt stroke renders as 2 physical pixels
    /// on a Retina screen and reads heavy. `backingAlignedRect` snaps the rect to the device pixel
    /// grid first so the inset stroke lands on whole pixels instead of being smeared by antialiasing.
    ///
    /// Overlay-only, drawn outside the annotation CTM torn down just above, over the outermost
    /// preview pixels — the exported PNG is re-flattened from the source image
    /// (`ExportSnapshot.flattened()`, which never calls back into this view), so nothing drawn here
    /// can reach it.
    private func drawImageEdge(in ctx: CGContext) {
        let hairline = 1 / max(window?.backingScaleFactor ?? 2, 1)
        let aligned = backingAlignedRect(bounds, options: [.alignAllEdgesNearest])
            .insetBy(dx: hairline / 2, dy: hairline / 2)
        guard aligned.width > 0, aligned.height > 0 else { return }
        ctx.setLineWidth(hairline)
        ctx.setStrokeColor(Theme.Color.line.cgColor)
        ctx.stroke(aligned)
    }

    /// `Theme.Color.line` above is a dynamic `NSColor`; `draw(_:)` re-resolves it correctly on every
    /// call because AppKit already sets the current drawing appearance for that pass, but nothing
    /// re-invokes `draw(_:)` just because the system appearance flipped while the window sat idle —
    /// so ask for a redraw explicitly, the same reason `ToolbarGroupView` forwards this hook.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: - Mouse (drag to draw)

    override func mouseDown(with event: NSEvent) {
        let p = toImage(convert(event.locationInWindow, from: nil))
        guard currentTool.isDragTool else {
            beginTextInteraction(at: p)
            return
        }
        // ⌥-click while the step tool is active means "delete", not "place" (issue #276, option
        // C) — checked before the normal drag-to-draw path below, and consuming the whole press
        // regardless of whether it actually landed on a badge: a user holding ⌥ meant to delete
        // one, and a near-miss silently placing a brand-new badge instead would be a worse surprise
        // than the press doing nothing. See `deleteStepBadge(at:)`.
        if currentTool == .step, event.modifierFlags.contains(.option) {
            deleteStepBadge(at: p)
            return
        }
        dragStart = p
        setDraft(currentTool.makeAnnotation(
            from: p, to: p, style: currentStyle,
            stepNumber: nextStepNumber, spotlightBorder: SettingsStore.spotlightBorderEnabled
        ))
    }

    override func mouseDragged(with event: NSEvent) {
        let raw = toImage(convert(event.locationInWindow, from: nil))
        guard currentTool.isDragTool else {
            dragGrabbedText(to: raw)
            return
        }
        guard let start = dragStart else { return }
        let p = event.modifierFlags.contains(.shift) ? currentTool.constrainedEnd(from: start, to: raw) : raw
        setDraft(currentTool.makeAnnotation(
            from: start, to: p, style: currentStyle,
            stepNumber: nextStepNumber, spotlightBorder: SettingsStore.spotlightBorderEnabled
        ))
    }

    override func mouseUp(with event: NSEvent) {
        let raw = toImage(convert(event.locationInWindow, from: nil))
        guard currentTool.isDragTool else {
            endTextInteraction(at: raw)
            return
        }
        guard let start = dragStart else { return }
        let p = event.modifierFlags.contains(.shift) ? currentTool.constrainedEnd(from: start, to: raw) : raw
        dragStart = nil
        // Clear the draft first so its band is repainted whether or not the drag is kept.
        setDraft(nil)

        // Ignore a stray click with no real drag — unless the tool places on a click regardless
        // (`.step`: a badge is placed, not dragged out, so it needs no minimum travel).
        if currentTool.placesOnClick || hypot(p.x - start.x, p.y - start.y) >= Self.dragThreshold,
           let annotation = currentTool.makeAnnotation(
               from: start, to: p, style: currentStyle,
               stepNumber: nextStepNumber, spotlightBorder: SettingsStore.spotlightBorderEnabled
           ) {
            addAnnotation(annotation)
        }
    }

    /// The badge number the NEXT `.step` placement should use — however many `StepAnnotation`s are
    /// already committed, plus one. See `StepAnnotation`'s doc comment for why this is computed from
    /// the array rather than carried as separate counter state (undo needs no bookkeeping of its
    /// own this way — it falls out of `setAnnotations` swapping the whole array).
    private var nextStepNumber: Int {
        annotations.lazy.compactMap { $0 as? StepAnnotation }.count + 1
    }

    // MARK: - Step badge deletion (issue #276, option C)

    /// Removes the step badge under `point` (image-pixel space), if any, and renumbers the ones that
    /// remain — one undoable snapshot swap via `setAnnotations`, so a single ⌘Z restores both the
    /// badge and the numbering it displaced. A miss (⌥-click landing on empty canvas, or on some
    /// other annotation type) does nothing: this is scoped to step badges only, per the issue's
    /// chosen option — no general select tool, no context menu, no hit-testing for anything else.
    private func deleteStepBadge(at point: CGPoint) {
        guard let index = hitTestStepBadge(at: point) else { return }
        var next = annotations
        next.remove(at: index)
        setAnnotations(Self.renumbered(next))
    }

    /// Topmost committed step badge whose plate contains `point` — same topmost-first search
    /// `hitTestText(at:)` uses and for the same reason: overlapping badges are picked up in the
    /// order they are drawn, i.e. whichever one is actually visible at that point. Hit-tested by
    /// `StepAnnotation.contains(_:)`, a plain point-in-circle test — the badge is a filled plate, so
    /// no fat-stroke tolerance is needed the way a thin arrow line would.
    private func hitTestStepBadge(at point: CGPoint) -> Int? {
        for index in annotations.indices.reversed() {
            guard let step = annotations[index] as? StepAnnotation, step.contains(point) else { continue }
            return index
        }
        return nil
    }

    /// Renumbers every `StepAnnotation` in `annotations` sequentially in array order (1, 2, 3 …),
    /// leaving every other annotation and the array's own order untouched. `StepAnnotation.number`
    /// is baked in at placement time and never recomputed on its own (see that struct's doc
    /// comment) — deleting one from the middle is the one gap in that invariant issue #276 opens
    /// up, so this is the one place that revisits an already-placed badge's number, and it rebuilds
    /// the whole array rather than mutating in place, matching how every other edit here works.
    private static func renumbered(_ annotations: [Annotation]) -> [Annotation] {
        var nextNumber = 1
        return annotations.map { annotation in
            guard var step = annotation as? StepAnnotation else { return annotation }
            step.number = nextNumber
            nextNumber += 1
            return step
        }
    }

    /// How far the pointer has to travel before a press counts as a drag rather than a click, in
    /// image pixels. Shared by the shape tools (which reject anything below it as a stray click)
    /// and the text tool (which reads below it as "edit this caption" and above it as "move it"),
    /// so the hand cannot mean two different things to two tools.
    private static let dragThreshold: CGFloat = 2

    /// Swaps the live draft and invalidates only the union of what it covered and what it covers now.
    ///
    /// This is the whole point of the dirty-rect path: a drag fires at 60–120 Hz, and `needsDisplay
    /// = true` made every one of those events re-blit the entire base image (~15 MP on a 5K capture)
    /// plus re-render every committed annotation. Both rects are needed — the old one to erase the
    /// previous outline, the new one to paint the current one.
    private func setDraft(_ new: Annotation?) {
        let old = draft
        draft = new

        var dirty = CGRect.null
        if let old { dirty = dirty.union(invalidationRect(for: old)) }
        if let new { dirty = dirty.union(invalidationRect(for: new)) }
        guard !dirty.isNull, !dirty.isEmpty else { return }
        setNeedsDisplay(dirty)
    }

    // MARK: - Annotations & undo

    /// Each committed annotation is one undoable step; snapshot swaps are self-inverting so
    /// redo works and hitting an undo/redo boundary is a harmless no-op.
    ///
    /// A snapshot swap can add or remove anything anywhere, so this invalidates the whole view — but
    /// unlike a drag it happens once per commit/undo/redo, not once per mouse event, so there is
    /// nothing to optimize here.
    private func setAnnotations(_ new: [Annotation]) {
        let old = annotations
        annotations = new
        undo.registerUndo(withTarget: self) { target in
            target.setAnnotations(old)
        }
        needsDisplay = true
        onHistoryChange?()
        // Wake XCUITest waiters that observe annotation count via accessibilityValue.
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    private func addAnnotation(_ annotation: Annotation) {
        setAnnotations(annotations + [annotation])
    }

    /// Swaps the array **without registering an undo step** — the live frames of a text move, and
    /// the bookkeeping around an editing session.
    ///
    /// Every one of those callers ends by handing `setAnnotations` the final array, which registers
    /// the whole gesture as the single step it was. Painting the intermediate frames through the
    /// undoable path instead would put one entry per mouse event on the stack, and a caption nudged
    /// across the picture would take fifty ⌘Z to undo.
    ///
    /// - Parameter dirty: the band to repaint, view points. Omitted means "no idea" and repaints
    ///   everything, which is right for a session opening or closing (once per gesture); a move
    ///   passes the union of the two positions, the same economy `setDraft` makes for a shape.
    private func setAnnotationsSilently(_ new: [Annotation], dirty: CGRect? = nil) {
        annotations = new
        if let dirty, !dirty.isNull, !dirty.isEmpty {
            setNeedsDisplay(dirty)
        } else {
            needsDisplay = true
        }
    }

    // MARK: - Text tool

    /// A caption being typed. Everything here is what it takes to fold the result into the history
    /// as *one* step whichever way the session ends.
    private struct TextSession {
        let field: CanvasTextEditor
        /// The annotations as they were when the session opened. A cancel restores this silently; a
        /// commit registers its single undoable swap against it, so undo lands exactly here.
        let annotationsBefore: [Annotation]
        /// Where the caption goes back in z-order when an existing one is being re-edited; `nil`
        /// for a new one, which is appended on top.
        let replacingIndex: Int?
        /// Top-left of the block, image-pixel space.
        let origin: CGPoint
        /// The style this caption will commit in (issue #246).
        ///
        /// Seeded once, in `openTextSession`, from the lifted caption's own colour/size when
        /// re-editing, or from the toolbar's `currentStyle` for a brand-new one — **not** re-read
        /// from `currentStyle` at commit time, which is the bug this field exists to fix: without a
        /// session-local copy, re-opening a red caption while the toolbar sits on blue would repaint
        /// it blue the instant the field appeared, and commit it blue on top of that. `var` because
        /// the toolbar may still change colour/size *while* the field is open (see `currentStyle`'s
        /// `didSet`), and that live choice has to win for the caption being typed right now.
        var style: AnnotationStyle
    }

    /// A committed caption a text-tool press landed on.
    private struct GrabbedText {
        let index: Int
        let text: TextAnnotation
        /// The array before the move began — what one undo step returns to.
        let before: [Annotation]
    }

    /// A text-tool press means one of three things, and this settles the first two: finish whatever
    /// was already being typed, then note whether the press landed on an existing caption. Which of
    /// *move* or *re-edit* it was is only decided on mouse-up, by whether the pointer travelled.
    private func beginTextInteraction(at point: CGPoint) {
        commitTextSession()
        textPressStart = point
        grabbedText = hitTestText(at: point).map {
            GrabbedText(index: $0.index, text: $0.text, before: annotations)
        }
    }

    /// Live frames of a caption being dragged. Invalidates the union of where it was and where it
    /// now is, for the same reason `setDraft` does — a drag fires at 60–120 Hz and repainting the
    /// whole document each time re-blits the entire base image.
    private func dragGrabbedText(to point: CGPoint) {
        guard let start = textPressStart, let grabbed = grabbedText,
              annotations.indices.contains(grabbed.index) else { return }

        var moved = grabbed.text
        moved.origin = CGPoint(x: grabbed.text.origin.x + (point.x - start.x),
                               y: grabbed.text.origin.y + (point.y - start.y))

        let dirty = invalidationRect(for: annotations[grabbed.index])
            .union(invalidationRect(for: moved))
        var next = annotations
        next[grabbed.index] = moved
        setAnnotationsSilently(next, dirty: dirty)
    }

    /// Release: commit a move, open an existing caption for editing, or start a new one.
    private func endTextInteraction(at point: CGPoint) {
        guard let start = textPressStart else { return }
        textPressStart = nil
        let grabbed = grabbedText
        grabbedText = nil

        guard let grabbed else {
            // Empty canvas. A drag here is not a shape and not a gesture the tool has any other
            // meaning for, so it is read as a click at the point it started from.
            openTextSession(origin: start, replacing: nil, initialText: "")
            return
        }

        guard hypot(point.x - start.x, point.y - start.y) >= Self.dragThreshold else {
            openTextSession(origin: grabbed.text.origin,
                            replacing: grabbed.index,
                            initialText: grabbed.text.string)
            return
        }

        // One undo step for the whole move: rewind to the pre-drag array without registering
        // anything, then let `setAnnotations` register that single swap.
        let moved = annotations
        annotations = grabbed.before
        setAnnotations(moved)
    }

    /// Topmost committed caption whose painted area contains `point` (image-pixel space). Topmost,
    /// so overlapping captions are picked up in the order they are drawn — the one you can see.
    private func hitTestText(at point: CGPoint) -> (index: Int, text: TextAnnotation)? {
        for index in annotations.indices.reversed() {
            guard let text = annotations[index] as? TextAnnotation else { continue }
            if text.hitBounds.contains(point) { return (index, text) }
        }
        return nil
    }

    /// Puts the editing field on the canvas and hands it the keyboard.
    ///
    /// When an existing caption is being re-edited it is lifted out of the array for the duration:
    /// the field draws it, and leaving the committed copy underneath would double-strike every
    /// glyph. `annotationsBefore` still holds it, so a cancel puts it straight back.
    ///
    /// **Style (issue #246): a reopened caption starts from its own style, not the toolbar's.** The
    /// lifted caption's colour and size are read off it *before* it comes out of the array below,
    /// and become the session's seed; only a brand-new caption (no `index`) seeds from
    /// `currentStyle`, since it has no prior style to inherit. Either way the toolbar keeps editing
    /// the session live from that point on — see `currentStyle`'s `didSet` — this only decides what
    /// the field looks like the instant it opens.
    private func openTextSession(origin: CGPoint, replacing index: Int?, initialText: String) {
        let before = annotations
        let style: AnnotationStyle
        if let index, annotations.indices.contains(index),
           let existing = annotations[index] as? TextAnnotation {
            // `lineWidth` plays no part in how text is drawn or previewed (`TextAnnotation` has no
            // stroke), so it is carried over from the toolbar purely to keep `AnnotationStyle` a
            // complete value — nothing reads it back out on this path.
            style = AnnotationStyle(
                color: existing.color,
                lineWidth: currentStyle.lineWidth,
                fontSize: existing.fontSize
            )
        } else {
            style = currentStyle
        }

        if let index, annotations.indices.contains(index) {
            var without = annotations
            without.remove(at: index)
            setAnnotationsSilently(without)
        }

        let field = CanvasTextEditor(anchorTopLeft: toView(origin))
        field.onCancel = { [weak self] in self?.cancelTextSession() }
        field.string = initialText
        field.apply(style: style, pointsPerPixel: pointsPerPixel)
        addSubview(field)
        // Caret at the end rather than the whole string selected: re-opening a caption to add a
        // word is the common case, and a select-all would make the next keystroke destroy it.
        field.setSelectedRange(NSRange(location: (initialText as NSString).length, length: 0))
        window?.makeFirstResponder(field)

        textSession = TextSession(
            field: field,
            annotationsBefore: before,
            replacingIndex: index,
            origin: origin,
            style: style
        )
    }

    /// Ends the live session and folds what was typed into the history as exactly one step.
    ///
    /// Reached from every route out of typing — ⌘↩, a click elsewhere on the canvas, switching
    /// tools, and an export (`EditorWindowController.export(_:)` calls this before it snapshots, so
    /// a caption still being typed when ⌘S is pressed is in the file rather than lost).
    ///
    /// Empty text is a **removal**, not an empty annotation: it is how an existing caption is
    /// deleted, and it is what stops a stray click on the canvas from leaving something in the
    /// history that can be neither seen nor found. A session that changed nothing registers nothing
    /// at all — clicking the canvas twice with the text tool must not cost two ⌘Z to unwind.
    func commitTextSession() {
        guard let session = textSession else { return }
        let typed = session.field.string
        closeTextSession()

        // `session.style`, not `currentStyle` (issue #246): the session's own seeded/live-updated
        // style is the one the field was actually showing, and the toolbar may since have moved on
        // to whatever the *next* caption should look like — most obviously by `didSet` above having
        // nothing left to forward to once this session closes.
        let committed = TextAnnotation(origin: session.origin, string: typed, style: session.style)
        // Back to the pre-session array first: it is what a registered swap has to undo *to*, and
        // what to simply leave in place when nothing actually changed.
        setAnnotationsSilently(session.annotationsBefore)

        var next = session.annotationsBefore
        if let index = session.replacingIndex, next.indices.contains(index) {
            guard committed != next[index] as? TextAnnotation else { return }
            if committed.isEmpty { next.remove(at: index) } else { next[index] = committed }
        } else {
            guard !committed.isEmpty else { return }
            next.append(committed)
        }
        setAnnotations(next)
    }

    /// Esc: throws the session away without touching the history — including a caption that was
    /// lifted out of the array to be re-edited, which comes straight back.
    private func cancelTextSession() {
        guard let session = textSession else { return }
        closeTextSession()
        setAnnotationsSilently(session.annotationsBefore)
    }

    /// Takes the field down and hands first responder back to the canvas, so the editor's own
    /// ⌘-chords resume being the canvas's. Split out because commit and cancel both need it, and
    /// neither may leave the field on screen while it works out what the text meant.
    private func closeTextSession() {
        guard let session = textSession else { return }
        textSession = nil
        session.field.removeFromSuperview()
        window?.makeFirstResponder(self)
    }

    /// Undo, from every route into the history that is not the text field's own ⌘Z.
    ///
    /// **A caption still being typed is committed first**, which is the contract
    /// `EditorWindowController.export(_:)` already follows before it snapshots: any entry point
    /// that moves the history has to close the session first, or `TextSession.annotationsBefore` —
    /// captured when the field opened — goes stale, and the eventual `commitTextSession()` writes
    /// that stale array back over whatever the undo did, silently and without a history step of its
    /// own. The keyboard ⌘Z never reached this trap (the field claims the chord for itself while it
    /// is up, see `handleEditorKeyEquivalent`), but the toolbar's Undo button and Screenshot ▸ Undo
    /// in the main menu both land here with the field still on screen.
    ///
    /// What the user sees, once the session is closed: the commit is a registration like any other,
    /// so it joins the undo group AppKit has open for the click that got here, and `undo()` closes
    /// that group before undoing it. The press therefore spends itself on the caption — which
    /// disappears, and comes back with Redo, rather than being lost. That is the honest reading of
    /// "undo" for work that was still in progress; the shape drawn before it takes a second press,
    /// which it would have taken anyway.
    func performUndo() {
        commitTextSession()
        undo.undo()
        needsDisplay = true
    }

    /// Redo. Same session contract as `performUndo()` above, with one consequence worth naming:
    /// committing a caption is a *new* edit, and a new edit discards the redo branch — so a redo
    /// pressed mid-caption lands the caption and then finds nothing left to redo. Every editor
    /// behaves that way about a fresh edit; the alternative here is leaving the stale
    /// `annotationsBefore` corruption in place, which is not a trade.
    func performRedo() {
        commitTextSession()
        undo.redo()
        needsDisplay = true
    }

    /// Whether a step is available in either direction. Read by `EditorWindowController`'s
    /// `validateMenuItem(_:)` to grey out Edit ▸ Undo / Redo at the ends of the history — the
    /// calls above stay no-ops at a boundary, so this is about honest chrome, not safety.
    var canUndo: Bool { undo.canUndo }
    var canRedo: Bool { undo.canRedo }

    /// Point-in-time hand-off of the current state (base image + committed annotations) for a
    /// background export. Used by both copy and save; re-readable, so exporting again after more
    /// edits reflects the new state.
    ///
    /// Read this on the main thread and *then* hop off: taking the snapshot here is exactly what
    /// makes the export immune to a concurrent edit — `annotations` is copied while no edit can be
    /// in progress, and the flatten that follows works only from that copy. The live `draft` is
    /// deliberately excluded: only committed shapes are exported.
    ///
    /// A caption still being typed is *not* excluded on the same grounds — unlike a half-dragged
    /// rectangle it is something the user has already written down, and losing it to a ⌘S would be
    /// indefensible. It is committed first, by the caller: `EditorWindowController.export(_:)`
    /// calls `commitTextSession()` before reading this. Doing it there rather than in this getter
    /// keeps the property a plain read — a getter that silently moved the undo history would be a
    /// trap for the next caller to find.
    var exportSnapshot: ExportSnapshot {
        ExportSnapshot(base: baseImage, annotations: annotations)
    }

    // MARK: - Keyboard shortcuts

    /// Hardware key codes (ANSI US positions). Using keyCode — not `charactersIgnoringModifiers` —
    /// so ⌘Z / ⌘C / ⌘S keep working on Russian and any other layout. Values match
    /// `kVK_ANSI_*` from HIToolbox.
    private enum ANSIKey {
        static let a: UInt16 = 0
        static let s: UInt16 = 1
        static let c: UInt16 = 8
        static let v: UInt16 = 9
        static let x: UInt16 = 7
        static let z: UInt16 = 6
        static let equals: UInt16 = 24   // ⌘= / ⌘+ (plus is shift-equals)
        static let minus: UInt16 = 27
        static let zero: UInt16 = 29
        static let returnKey: UInt16 = 36
        static let keypadEnter: UInt16 = 76
        static let keypadPlus: UInt16 = 69
        static let keypadMinus: UInt16 = 78
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleEditorKeyEquivalent(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    /// Shared by the canvas and the editor window (window-level fallback when first responder
    /// is not the canvas — e.g. after interacting with a control that still accepts keys).
    ///
    /// **Overlap with the main menu (issues #155, #161).** Four of the chords below — ⌘Z, ⇧⌘Z,
    /// ⌘C, ⌘S — are also `keyboardShortcut`s on the menu bar's items, which are SwiftUI commands
    /// (`EditorCommands`). That is deliberate, and it is not a double-fire: a key-down event is
    /// offered to the key-equivalent routes *in sequence* and the first one to claim it ends the
    /// dispatch, so for any single press exactly one of the two fires. Which one depends on
    /// AppKit's ordering of the window/view pass against the main-menu pass, which this codebase
    /// cannot verify from the outside — the same reason `EditorWindow` keeps two independent
    /// routes for Esc (see its `cancelOperation(_:)` comment). Either way both land in the same
    /// `EditorWindowController` action methods, so the outcome is identical.
    ///
    /// It is also not redundant, for two reasons. Menu key equivalents are matched by *character*:
    /// correct on a Cyrillic or Greek layout (AppKit falls back to the ASCII-capable layout for
    /// ⌘-chords), but on a Latin non-QWERTY layout such as Dvorak the menu matches where the letter
    /// moved to, while the key codes below match the physical key position this app has always
    /// used. And a SwiftUI item fires nothing while it is disabled, so this path is also what keeps
    /// the chords working through any lag in the cached state those items are enabled from
    /// (`EditorCommandState`). ⌘+ / ⌘- / ⌘0 have no menu item at all and are only reachable here.
    @discardableResult
    func handleEditorKeyEquivalent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command) else { return false }
        // Ignore when Option/Control are held so we don't fight system chords.
        guard !flags.contains(.option), !flags.contains(.control) else { return false }

        let shift = flags.contains(.shift)

        // While a caption is being typed the standard editing chords belong to the field, not to
        // the editor: ⌘Z has to undo the typing rather than the last shape, and ⌘C has to copy the
        // selected characters rather than flatten the whole capture. Claiming them here — returning
        // `true` — is what keeps the main menu bar's own ⌘Z / ⌘C from taking them instead: those
        // are SwiftUI command items, which are not nil-target, so nothing would consult the
        // responder chain on the field's behalf (issue #161). ⌘X / ⌘V / ⌘A have no menu item at
        // all and would otherwise reach nothing.
        //
        // ⌘S is deliberately *not* claimed. Saving mid-caption is a real intention, and
        // `EditorWindowController.export(_:)` commits the pending text before it snapshots, so the
        // words are in the file.
        if let field = textSession?.field {
            switch event.keyCode {
            case ANSIKey.returnKey, ANSIKey.keypadEnter:
                // ⌘↩ ends the caption. Plain ↩ stays a newline — a caption is often two lines, and
                // there is no other key that could mean "line break" here.
                commitTextSession()
                return true
            case ANSIKey.z:
                if shift { field.undoManager?.redo() } else { field.undoManager?.undo() }
                return true
            case ANSIKey.a:
                field.selectAll(nil)
                return true
            case ANSIKey.c:
                field.copy(nil)
                return true
            case ANSIKey.x:
                field.cut(nil)
                return true
            case ANSIKey.v:
                field.paste(nil)
                return true
            default:
                break
            }
        }

        switch event.keyCode {
        case ANSIKey.z:
            if shift { performRedo() } else { performUndo() }
            return true
        case ANSIKey.c:
            onRequestCopy?()
            return true
        case ANSIKey.s:
            onRequestSave?()
            return true
        case ANSIKey.equals, ANSIKey.keypadPlus:
            onZoomIn?()
            return true
        case ANSIKey.minus, ANSIKey.keypadMinus:
            onZoomOut?()
            return true
        case ANSIKey.zero:
            onZoomFit?()
            return true
        default:
            return false
        }
    }
}
