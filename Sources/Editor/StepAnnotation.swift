import CoreGraphics
import CoreText
import Foundation

/// A numbered step badge (issue #264) — a filled circular plate with a numeral in it, for
/// sequences like "click here, then here, then here". Deliberately **just** the number: the
/// reference (Xnip) attaches a text field to every badge whose contents never reach the exported
/// image at all, and this repo does not copy a control that does nothing to the output — a caption
/// next to a step is what the text tool is already for.
///
/// **Numbering is fixed at placement time, not derived from the render loop.** `CanvasView` computes
/// `number` once, from how many `StepAnnotation`s are already in the array, and bakes it into the
/// struct the moment the badge is placed. Deriving it instead from an annotation's position *during*
/// rendering was considered and rejected: `CanvasView.draw(_:)` filters the committed annotations by
/// dirty rect before handing them to the renderer (see that method), so a badge outside the
/// repainted band would silently drop out of a position-based count and renumber every badge after
/// it. A stored, placement-time number can't do that — it is baked in once and never recomputed.
///
/// **Undo removes the last badge and the counter goes back with it, with no counter state anywhere**
/// — undo replaces the whole `annotations` array (`CanvasView.setAnnotations`), and the next badge's
/// number is read straight off however many `StepAnnotation`s are left, so undoing past a placement
/// undoes its number too, for free.
///
/// **Deleting from the middle (issue #276, option C — ⌥-click a badge with the step tool active)
/// does force the numbering decision this comment used to defer.** `CanvasView.deleteStepBadge(at:)`
/// removes the hit badge and then renumbers every remaining `StepAnnotation` sequentially in array
/// order (1, 2, 3 …) in the same undoable snapshot — the array order is already the only place a
/// "this badge's position in the sequence" fact lives, so that is what drives it. One ⌘Z restores
/// both the removed badge and the numbers it displaced.
///
/// **The plate is stroked with a contrast rim, in the numeral's own colour, before the numeral is
/// drawn.** A rendered preview surfaced a real legibility failure: a flat-filled plate is drawn
/// over an unknowable screenshot, and a red badge landing on a red UI element in the capture
/// nearly disappears — no edge separates the two reds at all. That is the identical problem
/// `TextAnnotation` already solves for its caption ink with a contrasting halo, and it gets the
/// identical answer here: one contrast rule (`TextAnnotation.haloColor(forInk:)`, reused via
/// `numeralColor(forPlate:)`) now serves both the numeral *and* the rim, so the rim is always
/// white on the four dark palette colours and black on amber — whichever colour makes the numeral
/// legible also makes the rim legible, by construction. This is a deliberate, small departure from
/// the reference app: Xnip's badge is a plain filled circle with no rim at all. It is also a
/// single constant away from being removed — dropping the stroke call in `draw(in:)` (and the
/// `rimWidth` property) reverts to Xnip's plain plate exactly, with nothing else to unwind.
struct StepAnnotation: Annotation {
    var center: CGPoint // image-pixel space
    var number: Int
    var color: CGColor
    /// Badge-size basis, image pixels — the step tool's OWN remembered value
    /// (`AnnotationStyle.stepSize`), independent of the shape tools' stroke width as of issue #277
    /// (see that property's doc comment for why). Named `size` rather than `lineWidth`: a badge has
    /// no stroke of its own weighted by this value — the contrast rim below is a fixed fraction of
    /// `radius`, not of this — it is purely what `radius` scales from.
    var size: CGFloat

    init(center: CGPoint, number: Int, style: AnnotationStyle = .default) {
        self.center = center
        self.number = number
        self.color = style.color
        self.size = style.stepSize
    }

    /// Badge radius, derived from `size` so the badge still scales with a size control (issue
    /// #264) — a named property, not inlined in both `draw` and `pixelBounds`, for the same reason
    /// `ArrowAnnotation.headLength` is one: the two can never drift out of sync about what shape
    /// actually gets drawn. With `Theme.Stroke.all == [3, 6, 9]` (the ladder the step tool's size
    /// control still steps through — see `EditorToolbar.makeSizeItem`) this gives 13.5 / 27 / 40.5 px
    /// radii on a retina capture, exactly as before #277's decoupling; only the *memory* moved, not
    /// the numbers.
    private var radius: CGFloat { size * 4.5 }

    /// Width of the contrast rim stroked around the plate — a named property alongside `radius`,
    /// for the same anti-drift reason: `draw(in:)` and `pixelBounds` both need the exact same
    /// number and must never compute it twice.
    private var rimWidth: CGFloat { radius * 0.12 }

    func draw(in ctx: CGContext) {
        ctx.saveGState()
        let plateRect = CGRect(x: center.x - radius, y: center.y - radius,
                               width: radius * 2, height: radius * 2)
        ctx.setFillColor(color)
        ctx.addEllipse(in: plateRect)
        ctx.fillPath()

        // Contrast rim (see the struct doc comment for why): stroked in the same colour the
        // numeral uses, so it always reads against the plate regardless of which of the five
        // palette colours the plate is.
        ctx.addEllipse(in: plateRect)
        ctx.setStrokeColor(Self.numeralColor(forPlate: color))
        ctx.setLineWidth(rimWidth)
        ctx.strokePath()

        if let path = numeralPath() {
            ctx.setFillColor(Self.numeralColor(forPlate: color))
            ctx.addPath(path)
            ctx.fillPath()
        }
        ctx.restoreGState()
    }

    /// The numeral's colour is picked with the exact same rule `TextAnnotation` uses for its
    /// legibility halo (`TextAnnotation.haloColor(forInk:)`), passing the badge's own fill as the
    /// "ink" — white on the four dark palette colours, black on amber. One rule, two callers: a
    /// badge's numeral has the identical contrast problem a caption's halo does (an unknowable
    /// background is not the issue here, but a picked plate colour that might be light or dark is),
    /// and there is no reason to duplicate the luma threshold to answer it a second time.
    private static func numeralColor(forPlate plate: CGColor) -> CGColor {
        TextAnnotation.haloColor(forInk: plate)
    }

    /// Bounding box centred on `center`, side `2 * radius`, inset by `size` for the antialiasing
    /// fringe around the plate's edge — the same slack `RectangleAnnotation` gives its stroke. That
    /// same `-size` slack also covers the contrast rim: the rim is a *centred* stroke of width
    /// `rimWidth` (`radius * 0.12`), so it straddles the plate's edge and reaches only
    /// `rimWidth / 2` == `radius * 0.06` beyond it — and `radius * 0.06` is `size * 0.27`
    /// (`radius == size * 4.5`), comfortably inside one full `size` of margin.
    var pixelBounds: CGRect {
        CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            .insetBy(dx: -size, dy: -size)
    }

    /// Whether `point` (image-pixel space) falls within the badge's plate — a plain point-in-circle
    /// test against `radius`, sufficient because the plate is a filled shape with no thin ink to
    /// miss (unlike, say, `ArrowAnnotation`'s stroke, which would need a fatter hit area than its
    /// line). The one caller today is `CanvasView.hitTestStepBadge(at:)`, for ⌥-click deletion
    /// (issue #276, option C).
    func contains(_ point: CGPoint) -> Bool {
        hypot(point.x - center.x, point.y - center.y) <= radius
    }

    // MARK: - Numeral layout

    /// Type size before the 2+-digit shrink below: large enough to read clearly inside the plate
    /// without touching its edge.
    private var baseTypeSize: CGFloat { radius * 1.15 }

    /// A laid-out numeral must fit inside the plate — measured against the line's own typographic
    /// width, not assumed from digit count, so "1" never shrinks needlessly and "10"/"99" always do.
    private var maxTypeWidth: CGFloat { radius * 1.5 }

    /// Every glyph of the numeral as one path, already positioned and centred on `center`.
    ///
    /// Pure Core Text + Core Graphics, no AppKit — `draw(in:)` runs on the export's background
    /// thread (`EditorWindowController.runExport`). Follows `TextAnnotation.glyphPath()`'s approach
    /// (lay out a `CTLine`, walk its runs, build `CGPath`s from the glyphs) but fills once — a badge
    /// is a solid plate, not text over an arbitrary screenshot, so there is no halo to stroke first.
    private func numeralPath() -> CGPath? {
        let string = String(number)
        var typeSize = baseTypeSize
        var font = TextAnnotation.font(ofSize: typeSize)
        var line = makeLine(string, font: font)
        var width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))

        // Shrink to fit for 2+ digit numbers: scale the type size down by the same ratio the
        // measured width overshoots by, then re-lay-out once at the corrected size. One correction
        // is enough — width scales ~linearly with type size for a fixed string.
        if width > maxTypeWidth, width > 0 {
            typeSize *= maxTypeWidth / width
            font = TextAnnotation.font(ofSize: typeSize)
            line = makeLine(string, font: font)
            width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        }

        // Centre on `center` using the line's own typographic ascent/descent, not the ink's bounding
        // box, so "1" and "10" share one baseline instead of each centering on its own ink height.
        let ascent = CTFontGetAscent(font)
        let descent = CTFontGetDescent(font)
        let baseline = CGPoint(x: center.x - width / 2, y: center.y - (ascent - descent) / 2)

        let path = CGMutablePath()
        let runs = CTLineGetGlyphRuns(line)
        for index in 0..<CFArrayGetCount(runs) {
            let run = unsafeBitCast(CFArrayGetValueAtIndex(runs, index), to: CTRun.self)
            append(run, baseline: baseline, to: path)
        }
        return path.isEmpty ? nil : path
    }

    private func makeLine(_ string: String, font: CTFont) -> CTLine {
        let attributes = [kCTFontAttributeName: font] as CFDictionary
        let attributed = CFAttributedStringCreate(kCFAllocatorDefault, string as CFString, attributes)
            ?? CFAttributedStringCreate(kCFAllocatorDefault, "" as CFString, attributes)!
        return CTLineCreateWithAttributedString(attributed)
    }

    /// Same run-local-font approach as `TextAnnotation.append(_:baseline:to:)`, and for the same
    /// reason: glyph ids only make sense against the exact face Core Text laid the run out in.
    private func append(_ run: CTRun, baseline: CGPoint, to path: CGMutablePath) {
        let count = CTRunGetGlyphCount(run)
        guard count > 0, let font = Self.runFont(of: run) else { return }

        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
        CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)

        for index in 0..<count {
            guard let glyph = CTFontCreatePathForGlyph(font, glyphs[index], nil) else { continue }
            path.addPath(glyph, transform: CGAffineTransform(
                translationX: baseline.x + positions[index].x,
                y: baseline.y + positions[index].y
            ))
        }
    }

    private static func runFont(of run: CTRun) -> CTFont? {
        let attributes = CTRunGetAttributes(run)
        let key = Unmanaged.passUnretained(kCTFontAttributeName).toOpaque()
        guard let value = CFDictionaryGetValue(attributes, key) else { return nil }
        return unsafeBitCast(value, to: CTFont.self)
    }
}
