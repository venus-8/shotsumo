import CoreGraphics
import Foundation // NSLock, for MosaicCache's cross-thread memo

/// Per-annotation stroke style. Colour and width are absolute (image pixels / sRGB) and are
/// baked into the exported PNG — never theme-dependent.
///
/// Defaults match the historical fixed style (red @ 6px) and the design tokens
/// `Theme.Annotation.red` + `Theme.Stroke.medium`.
struct AnnotationStyle {
    var color: CGColor
    var lineWidth: CGFloat
    /// Type size for `TextAnnotation`, image pixels. Carried in the same value as the stroke width
    /// rather than in a struct of its own because it is the same choice from the user's side — the
    /// toolbar control that sets one sets the other, depending on which tool is selected — and
    /// because a caption and a shape drawn in the same session should share their colour without
    /// two styles having to be kept in step.
    var fontSize: CGFloat = Theme.TextSize.medium
    /// Badge-size basis for `StepAnnotation`, image pixels — the step tool's OWN remembered size as
    /// of issue #277 (the half of it #280 left standing). Before this, `StepAnnotation` read its
    /// radius straight off `lineWidth`, so picking a thick stroke for a rectangle and then switching
    /// to the step tool changed the next badge's size with nothing on screen explaining why —
    /// exactly the coupling `fontSize` above already got split out of `lineWidth` for the text tool
    /// in #280. Same fix, same reasoning, applied to the one tool #280 didn't reach. Default matches
    /// `Theme.Stroke.medium`, the historical fixed size a badge drew at before per-tool memory
    /// existed at all.
    var stepSize: CGFloat = Theme.Stroke.medium

    /// Default ink for newly drawn shapes — visually identical to the pre-redesign fixed style.
    static var `default`: AnnotationStyle {
        AnnotationStyle(
            color: Theme.Annotation.redCG,
            lineWidth: Theme.Stroke.medium
        )
    }

    /// Redaction-mosaic block-size range (image pixels). A fixed block size under-pixelates large
    /// regions; instead the effective CIPixellate block size scales with the region's smaller side
    /// (see `AnnotationRenderer.drawBlur`) and is clamped to this range, so a small and a large
    /// selection both read as equally obscured. Captures are retina (~2×), so these read heavier
    /// than the numbers suggest. Domain constants, not brand tokens.
    static let pixelBlockMin: CGFloat = 14.0
    static let pixelBlockMax: CGFloat = 46.0

    /// Alpha of the black wash a `SpotlightAnnotation` paints over the whole image (issue #261). A
    /// domain constant, not a brand token: it is a property of how the dim reads, not a colour
    /// anyone would pick from a palette. The dim itself stays fixed at this alpha regardless of the
    /// toolbar's colour/stroke choice — those now drive only the optional outline around the hole
    /// (issue #279), never the wash. 0.55 sits in the middle of the "clearly backgrounded but still
    /// legible" range (0.5–0.6):
    /// light enough that a dimmed screenshot is still readable if the user looks at it, dark enough
    /// that the undimmed region reads as the obvious point of focus next to it.
    static let spotlightDim: CGFloat = 0.55

    /// Thickness of a text annotation's legibility halo, as a fraction of its font size — so the
    /// rim scales with the type instead of vanishing on a large caption and drowning a small one.
    /// Half of it ends up outside the letterform (see `TextAnnotation.draw(in:)`), which makes the
    /// visible rim ~1.6% of the type size on either side. A domain constant, not a brand token: it
    /// is a property of how the halo is painted, not a value anyone would pick from a palette.
    static let textHaloRatio: CGFloat = 0.16

    /// Bounds on `fontSize` for the text tool's continuous size control (issue #280). 8px is
    /// already close to unreadable at native resolution; 400px is well past anything a typical
    /// capture can usefully hold (a caption that size overruns most screenshots outright). Nothing
    /// in `TextAnnotation`'s layout math requires a narrower range — it lays out whatever size it
    /// is handed — so this is a UI sanity bound, not a rendering constraint.
    ///
    /// Applied in exactly two places, both of which import this rather than restating the numbers:
    /// `EditorToolbar`'s size field/stepper (typed entry and stepping) and
    /// `SettingsStore.lastUsedTextSize`'s getter/setter (so a value a past build wrote, or one
    /// hand-edited via `defaults write`, can never resolve to a size the canvas can't lay out).
    static let textSizeRange: ClosedRange<CGFloat> = 8...400

    /// Stepper increment for the same control, image pixels.
    static let textSizeStep: CGFloat = 2

    /// `value` pinned inside `textSizeRange` — the one clamp helper every caller above shares,
    /// rather than each repeating `min(max(...))` against the same two numbers.
    static func clampedTextSize(_ value: CGFloat) -> CGFloat {
        min(max(value, textSizeRange.lowerBound), textSizeRange.upperBound)
    }
}

/// An annotation renders itself into a context whose coordinate system is **image-pixel space**
/// (bottom-left origin, 1 unit == 1 pixel — the same space its geometry is stored in).
///
/// The exact same `draw(in:)` path is used for both the live on-screen overlay (where the target
/// context's CTM is scaled from pixels → view points) and the full-resolution flatten/export
/// (identity CTM). Shape-drawing logic therefore lives in exactly one place per shape, and adding
/// a new shape type requires no edits to existing types or to the render loop (open/closed).
protocol Annotation {
    func draw(in ctx: CGContext)

    /// Bounding box (image-pixel space) of everything this annotation paints — stroke width and any
    /// decoration (arrowhead, mosaic edge) included. The canvas maps it to view points to invalidate
    /// just the affected band instead of the whole document during a drag.
    ///
    /// Contract: it must never be *smaller* than what `draw(in:)` touches, or a drag would leave
    /// artifacts outside the invalidated area. Erring wide is free (a few extra repainted pixels);
    /// erring narrow is a visual bug. Each shape reports its own bounds, so a new shape type needs
    /// no edits elsewhere (open/closed, same as `draw(in:)`).
    var pixelBounds: CGRect { get }
}

/// Rectangle outline (no fill).
struct RectangleAnnotation: Annotation {
    var rect: CGRect // normalized, image-pixel space
    var color: CGColor
    var lineWidth: CGFloat

    init(rect: CGRect, style: AnnotationStyle = .default) {
        self.rect = rect
        self.color = style.color
        self.lineWidth = style.lineWidth
    }

    func draw(in ctx: CGContext) {
        ctx.saveGState()
        ctx.setStrokeColor(color)
        ctx.setLineWidth(lineWidth)
        ctx.setLineJoin(.round)
        ctx.stroke(rect)
        ctx.restoreGState()
    }

    /// Half the stroke straddles the path outward; a full line width of slack also absorbs the
    /// round join and antialiasing fringe.
    var pixelBounds: CGRect { rect.insetBy(dx: -lineWidth, dy: -lineWidth) }
}

/// Ellipse / circle outline (no fill).
struct EllipseAnnotation: Annotation {
    var rect: CGRect // normalized, image-pixel space
    var color: CGColor
    var lineWidth: CGFloat

    init(rect: CGRect, style: AnnotationStyle = .default) {
        self.rect = rect
        self.color = style.color
        self.lineWidth = style.lineWidth
    }

    func draw(in ctx: CGContext) {
        ctx.saveGState()
        ctx.setStrokeColor(color)
        ctx.setLineWidth(lineWidth)
        ctx.addEllipse(in: rect)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// The ellipse is inscribed in `rect`, so the same stroke slack as the rectangle covers it.
    var pixelBounds: CGRect { rect.insetBy(dx: -lineWidth, dy: -lineWidth) }
}

/// Redaction box: the underlying base-image region is pixelated into a crisp mosaic (not
/// Gaussian-blurred) — the standard clean redaction look. Unlike the vector shapes it can't render
/// from geometry alone — it needs the base pixels — so the actual pixelation is done by
/// `AnnotationRenderer`, which has access to the base image. Its `draw(in:)` is a no-op fallback
/// for any path that renders without a base. Style (colour/stroke) does not apply.
struct BlurAnnotation: Annotation {
    var rect: CGRect // normalized, image-pixel space
    // The mosaic block size is not stored: it is derived from the region size at render time
    // (`AnnotationRenderer.drawBlur`) so strength scales with the selection.

    /// Memoized mosaic for this exact region — filled in by `AnnotationRenderer` on first render.
    /// Excluded from the memberwise init (a `let` with a default value), so callers still just say
    /// `BlurAnnotation(rect:)`.
    let mosaic = MosaicCache()

    func draw(in ctx: CGContext) {} // handled specially by AnnotationRenderer (needs base image)

    /// `AnnotationRenderer.drawBlur` fills the *integral* crop of `rect`, which can round outward by
    /// up to a pixel on each side; one pixel of slack covers it.
    var pixelBounds: CGRect { rect.integral.insetBy(dx: -1, dy: -1) }
}

/// One-slot cache for a committed `BlurAnnotation`'s pixelated crop.
///
/// Pixelating is by far the most expensive thing the renderer does — crop → `CIImage` →
/// `clampedToExtent` → `CIPixellate` → `ciContext.createCGImage` (a GPU→CPU roundtrip). The canvas
/// re-renders every committed annotation on each mouse event, so without memoization two or three
/// redaction boxes on a 5K capture make drawing a new shape visibly janky.
///
/// Both inputs of a *committed* blur are immutable — its `rect` and the base image — so the result
/// can be computed once and reused for every later draw, overlay and export alike (they share the
/// one render path, so export gets the cached bytes too). A reference box is what makes this work
/// from inside a value-type annotation held in a `[Annotation]` the renderer only reads.
///
/// The live draft is rebuilt from scratch on every mouse event and therefore carries a fresh, empty
/// box each time — it keeps recomputing as its rect grows, which is the required behaviour.
///
/// **Thread safety.** This box is deliberately shared: the same committed `BlurAnnotation` instance
/// is reachable from the canvas's main-thread `draw(_:)` *and* from an `ExportSnapshot` that flattens
/// on a background thread — that sharing is the whole point of the memo (the export
/// reuses the mosaic the overlay already paid for). Two threads reading/computing/storing `cached`
/// unsynchronized is a data race, so every access goes through `lock`. `@unchecked Sendable` is
/// therefore honest: the only mutable state is `cached`, and it is never touched outside the lock.
final class MosaicCache: @unchecked Sendable {
    /// Both inputs are part of the key, not just the value: a mosaic is only valid for the exact crop
    /// it was sampled from, out of the exact image it was sampled from. Keying on them (rather than
    /// trusting the annotation to stay immutable) keeps the cache correct even if a region ever
    /// becomes editable. `CGImage` is a reference type, so identity comparison suffices — the canvas
    /// and the flatten path pass the very same instance.
    private var cached: (base: CGImage, crop: CGRect, mosaic: CGImage)?
    private let lock = NSLock()

    /// Returns the memoized mosaic for `crop` of `base`, computing and storing it on first use.
    ///
    /// `compute` runs **while holding the lock**, on purpose: it makes the whole read/compute/store
    /// one atomic step, so two threads asking for the same cold mosaic can neither race on `cached`
    /// nor both pay for the (expensive) pixelation. The cost is that a cold concurrent caller blocks
    /// instead of duplicating the work — acceptable here, since a committed blur is warmed by the
    /// canvas's very first draw and the export then only ever hits the fast path.
    func mosaic(for base: CGImage, crop: CGRect, compute: () -> CGImage?) -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        if let cached, cached.base === base, cached.crop == crop { return cached.mosaic }
        guard let fresh = compute() else { return nil }
        cached = (base, crop, fresh)
        return fresh
    }
}

/// Straight arrow: a shaft plus a filled triangular head at `end`, oriented for any drag
/// direction. The head scales with the line width.
struct ArrowAnnotation: Annotation {
    var start: CGPoint // tail, image-pixel space
    var end: CGPoint   // head (arrowhead tip), image-pixel space
    var color: CGColor
    var lineWidth: CGFloat

    init(start: CGPoint, end: CGPoint, style: AnnotationStyle = .default) {
        self.start = start
        self.end = end
        self.color = style.color
        self.lineWidth = style.lineWidth
    }

    /// Arrowhead geometry, as multiples of the line width. Shared by `draw(in:)` and `pixelBounds`
    /// so the invalidation rect can never drift out of sync with the head that is actually drawn.
    private var headLength: CGFloat { lineWidth * 4.5 }
    private var headWidth: CGFloat { lineWidth * 3.5 }

    func draw(in ctx: CGContext) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 0.0001 else { return }

        let ux = dx / length
        let uy = dy / length
        // Perpendicular unit vector.
        let px = -uy
        let py = ux

        // Where the shaft stops and the arrowhead begins.
        let baseX = end.x - ux * headLength
        let baseY = end.y - uy * headLength

        ctx.saveGState()
        ctx.setStrokeColor(color)
        ctx.setFillColor(color)
        ctx.setLineWidth(lineWidth)
        ctx.setLineCap(.round)

        // Shaft: tail → arrowhead base (stops short of the tip so it doesn't poke through).
        ctx.move(to: start)
        ctx.addLine(to: CGPoint(x: baseX, y: baseY))
        ctx.strokePath()

        // Filled triangular head.
        ctx.move(to: end)
        ctx.addLine(to: CGPoint(x: baseX + px * headWidth / 2, y: baseY + py * headWidth / 2))
        ctx.addLine(to: CGPoint(x: baseX - px * headWidth / 2, y: baseY - py * headWidth / 2))
        ctx.closePath()
        ctx.fillPath()

        ctx.restoreGState()
    }

    /// The tip sits at `end` and the tail at `start`, so everything drawn lives inside their
    /// bounding box widened by the head: the head's corners reach `headWidth / 2` perpendicular to
    /// the shaft, plus half a round line cap. `headLength` is the largest of those terms and is used
    /// as a single generous margin — cheap, and safely wider than the exact hull.
    var pixelBounds: CGRect {
        let box = CGRect(x: min(start.x, end.x),
                         y: min(start.y, end.y),
                         width: abs(end.x - start.x),
                         height: abs(end.y - start.y))
        return box.insetBy(dx: -headLength, dy: -headLength)
    }
}
