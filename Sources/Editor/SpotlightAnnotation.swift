import CoreGraphics

/// Dims the whole capture and leaves the drawn region at full brightness (issue #261) — the tool
/// Xnip calls a spotlight, for a shot where the reader has to be told where to look rather than
/// have the region outlined or redacted.
///
/// Unlike the vector shapes this can't render from its own geometry: the dim is a wash over the
/// **entire image**, and `draw(in:)` has no way to know the image's size (the same reason
/// `BlurAnnotation` is special-cased). So the actual painting is a collective pass in
/// `AnnotationRenderer.render(_:in:base:)`, run once before the per-annotation loop rather than as
/// one more entry in it — see that method for why a per-annotation approach cannot express "under
/// every other annotation, composited without double-dimming several holes at once".
///
/// **Colour and stroke width DO apply here, unlike `BlurAnnotation`** (issue #279). The dim alone
/// left the cleared region nearly invisible on a busy or already-bright capture, so the two
/// controls the toolbar already showed for this tool — colour and the stroke ladder — now paint an
/// outline around `rect` instead of sitting there inert. The outline is painted by the same
/// collective pass that paints the dim (`AnnotationRenderer.drawSpotlights`), and strictly AFTER
/// that pass's transparency layer closes — see that method's doc comment for why drawing it any
/// earlier would erase it.
///
/// **`showsBorder` is captured at creation, not read from `SettingsStore` live at render time.** A
/// preference toggled after a spotlight is already committed to an open capture must not reach back
/// and redraw that spotlight — the same "depends on the document, not on the drag" reasoning
/// `Tool.makeAnnotation`'s `stepNumber` parameter documents for a different value, applied here to
/// a value that instead depends on `SettingsStore` at the moment of creation.
///
/// **Multiple spotlights are allowed.** The rejected alternative — capping it at one — would be
/// arbitrary extra code: the transparency-layer compositing in `AnnotationRenderer` already handles
/// any number of holes without them double-dimming each other, so there is nothing to guard against
/// by restricting the count. This is the deliberate answer to the issue's "how many regions" open
/// question.
struct SpotlightAnnotation: Annotation {
    var rect: CGRect // normalized, image-pixel space — the region left undimmed
    var color: CGColor
    var lineWidth: CGFloat
    /// Whether an outline is stroked around `rect` (issue #279) — see the type's own doc comment
    /// for why this is snapshotted at creation instead of read live from `SettingsStore`.
    var showsBorder: Bool

    /// `showsBorder` has no default, unlike `style`: it names a real decision every caller has to
    /// make — mirroring `number` on `StepAnnotation`, which likewise has no default — rather than
    /// one that would silently default to "as if nobody had a preference either way."
    init(rect: CGRect, style: AnnotationStyle = .default, showsBorder: Bool) {
        self.rect = rect
        self.color = style.color
        self.lineWidth = style.lineWidth
        self.showsBorder = showsBorder
    }

    /// No-op: the real work happens in `AnnotationRenderer.render(_:in:base:)`, which paints every
    /// `SpotlightAnnotation` in one collective pass before the per-annotation loop even starts (and
    /// skips them there, having already been painted). A path that somehow renders without going
    /// through that entry point draws nothing, which is the same honest fallback `BlurAnnotation`
    /// takes for the same reason: this call has no access to the base image's dimensions.
    func draw(in ctx: CGContext) {}

    /// The whole image, because the dim layer paints everything, not just this one hole — so the
    /// bounding box has to be "everything", and this struct has no image size to report as a finite
    /// rect. `CanvasView.invalidationRect(for:)` already guards `p.isInfinite` and falls back to
    /// `bounds` (a full repaint), which is exactly correct here: any change to any spotlight (or to
    /// the draft while it grows) can change what the WHOLE image looks like, not just a local band.
    /// The outline added by issue #279 changes nothing about this. Note that it does NOT paint
    /// strictly inside `rect`: `CGContext.stroke(_:)` centres the line on the path, so the outline
    /// straddles the edge and reaches `lineWidth / 2` beyond it. That is irrelevant *here*, where
    /// the bound is already "everything" — but it is exactly why this must not later be narrowed to
    /// a finite bound of `rect` alone, which would clip the outer half of the outline.
    var pixelBounds: CGRect { .infinite }
}
