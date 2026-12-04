import CoreGraphics
import CoreImage

/// The single shape-drawing loop, shared by the on-screen overlay and the export pipeline.
/// The caller sets up the target context's coordinate system (identity for export, or a
/// pixel→point CTM for the overlay); this just iterates the annotations in z-order.
///
/// Vector shapes render themselves via `draw(in:)`. A `BlurAnnotation` is special-cased here
/// because it must sample the `base` pixels — a need the `draw(in:)` contract deliberately does
/// not carry, so existing shapes are untouched. `SpotlightAnnotation` is special-cased for the
/// opposite reason: it needs the image's *dimensions*, not its pixels, and it has to paint before
/// every other annotation rather than in z-order — see `drawSpotlights` below.
enum AnnotationRenderer {
    /// Core Image is expensive to spin up; build the context once and reuse it for every blur.
    private static let ciContext = CIContext()

    static func render(_ annotations: [Annotation], in ctx: CGContext, base: CGImage?) {
        // The dim is a layer over the image and UNDER every other annotation (issue #261), so it
        // has to run before the per-annotation loop rather than as one more entry in it — the loop
        // preserves z-order, and "under everything" is not a z-order position, it is a distinct pass.
        drawSpotlights(annotations, in: ctx, base: base)

        for annotation in annotations {
            if let blur = annotation as? BlurAnnotation {
                drawBlur(blur, in: ctx, base: base)
            } else if annotation is SpotlightAnnotation {
                continue // already painted above, collectively
            } else {
                annotation.draw(in: ctx)
            }
        }
    }

    /// Dims the whole image once, punching every `SpotlightAnnotation`'s rect back out to full
    /// brightness, then composites the result as a single layer under everything else — and, as of
    /// issue #279, strokes an outline around each hole that opted into one.
    ///
    /// **Why a transparency layer instead of an even-odd clip.** An even-odd fill rule was
    /// considered and rejected: two overlapping "holes" flip the overlap back to dimmed (even-odd
    /// counts crossings, so a point inside both holes has an even winding and is treated as
    /// "outside" the cleared region again). A transparency layer has no such parity problem — filling
    /// black at `spotlightDim` and then clearing each hole with `.clear` simply erases alpha, and
    /// erasing the same pixels twice is idempotent, so any number of overlapping holes composite
    /// correctly with no double-dimming anywhere (issue #261's "how many regions" question,
    /// deliberately answered as "as many as you like"). That reasoning is untouched by the outline:
    /// the outline pass below never runs inside this layer, so it never interacts with the `.clear`
    /// blend mode at all.
    ///
    /// **The outline MUST be stroked after `endTransparencyLayer()`, never inside it.** Everything
    /// drawn inside the layer — the dim fill AND every hole's `.clear` — is composited together only
    /// once the layer closes; until then, a stroke drawn inside it is just more content subject to
    /// every `.clear` fill that runs afterwards in that same layer, including a *later* spotlight's
    /// unrelated hole. Punch all the holes first, close the layer so the result is committed to
    /// `ctx`, and only then paint outlines straight onto `ctx` itself — nothing can erase them from
    /// there. This is exactly the bug the issue reported ("no stroke anywhere in that pass"): it is
    /// not merely that the dim pass never stroked, it's that stroking inside the transparency layer
    /// at all would have been silently erased by the very next hole punched through it.
    ///
    /// **A `BlurAnnotation` inside a dimmed region renders at full brightness.** `render(_:in:base:)`
    /// paints this dim before the per-annotation loop, and a blur blits its (opaque) mosaic pixels
    /// *in* that loop — so a redaction box sitting inside a spotlighted area comes out fully bright,
    /// undimmed, even though visually it reads as "behind" the wash. That is literal compliance with
    /// issue #261 ("the dim is a layer over the image, under the annotations"), but it is a
    /// surprising result worth recording here rather than rediscovering later. It is left as is
    /// deliberately: putting the blur underneath the dim would mean splitting this single shared
    /// render loop into two passes — an image-modifying pass and a marks pass — and that would move
    /// where a blur sits relative to *every other shape drawn around it*, for every user who never
    /// touches the spotlight tool at all. That is a bigger behavioural change than the oddity it
    /// would fix, for a combination (blur regions + spotlight regions in the same capture) that is
    /// its own edge case to begin with.
    private static func drawSpotlights(_ annotations: [Annotation], in ctx: CGContext, base: CGImage?) {
        let spotlights = annotations.compactMap { $0 as? SpotlightAnnotation }
        guard !spotlights.isEmpty, let base else { return }

        let imageRect = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        ctx.saveGState()
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.setFillColor(CGColor(gray: 0, alpha: AnnotationStyle.spotlightDim))
        ctx.fill(imageRect)
        ctx.setBlendMode(.clear)
        for spotlight in spotlights {
            ctx.fill(spotlight.rect)
        }
        ctx.endTransparencyLayer()
        ctx.restoreGState()

        // Outline pass (issue #279) — deliberately its own loop, run only after the layer above has
        // closed. See this method's doc comment for why drawing it any earlier would erase it.
        for spotlight in spotlights where spotlight.showsBorder {
            ctx.saveGState()
            ctx.setStrokeColor(spotlight.color)
            ctx.setLineWidth(spotlight.lineWidth)
            ctx.setLineJoin(.round)
            ctx.stroke(spotlight.rect)
            ctx.restoreGState()
        }
    }

    /// Crops the blur's rect out of the base image, pixelates it into a crisp mosaic, and draws it
    /// back in place. The base CGImage is top-left origin while annotation geometry is bottom-left,
    /// so the crop rect is flipped on Y; the pixelated crop is then drawn into the bottom-left rect
    /// (matching how the caller drew the base). A degenerate / out-of-bounds crop is skipped.
    ///
    /// The mosaic itself is produced at most once per annotation and memoized in the annotation's
    /// `MosaicCache`: `rect` and `base` are fixed once the region is committed, so every later draw
    /// — including the export, which shares this render path — just blits the cached image. Only the
    /// cheap geometry below is redone per call.
    private static func drawBlur(_ blur: BlurAnnotation, in ctx: CGContext, base: CGImage?) {
        guard let base else { return }
        let bounds = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        let cropRect = blur.rect.integral.intersection(bounds)
        guard cropRect.width >= 1, cropRect.height >= 1 else { return }

        guard let output = blur.mosaic.mosaic(for: base, crop: cropRect, compute: {
            pixelate(cropRect, of: base)
        }) else { return }

        ctx.saveGState()
        ctx.draw(output, in: cropRect)
        ctx.restoreGState()
    }

    /// The expensive half of `drawBlur`, split out so it can sit behind the cache: pulls `cropRect`
    /// (bottom-left, image-pixel space) out of `base` and returns it as a mosaic.
    private static func pixelate(_ cropRect: CGRect, of base: CGImage) -> CGImage? {
        let topLeftCrop = CGRect(
            x: cropRect.minX,
            y: CGFloat(base.height) - cropRect.maxY,
            width: cropRect.width,
            height: cropRect.height
        )
        guard let cropped = base.cropping(to: topLeftCrop) else { return nil }

        // Scale the block size with the region's smaller side so small and large selections both
        // look equally obscured — a constant block size under-pixelates a big region. Bounded to
        // the presets.
        let side = min(cropRect.width, cropRect.height)
        let blockSize = max(AnnotationStyle.pixelBlockMin,
                            min(side / 12, AnnotationStyle.pixelBlockMax))

        // Crisp rectangular edges: clamp the crop's border pixels outward *before* pixelating so
        // the region stays fully opaque and never fades into transparency at its edge, mosaic with
        // the scaled block size, then crop the (now infinite, clamped) output back to the exact
        // crop extent so no bled pixels spill past the rectangle. Reading from `input.extent` fills
        // the integral rect exactly and opaquely. The block grid is centered on the crop's own
        // origin so it aligns consistently with the rect regardless of the crop's position in the
        // base image.
        let input = CIImage(cgImage: cropped)
        let center = CIVector(x: input.extent.origin.x, y: input.extent.origin.y)
        let pixelated = input
            .clampedToExtent()
            .applyingFilter("CIPixellate", parameters: [
                kCIInputScaleKey: blockSize,
                kCIInputCenterKey: center
            ])
            .cropped(to: input.extent)
        return ciContext.createCGImage(pixelated, from: input.extent)
    }
}

/// The single flatten pipeline used by BOTH copy and save, so they can never diverge.
///
/// Composites at full native pixel resolution: a bitmap context sized to the base image's exact
/// pixel dimensions (never resampled down), the base drawn 1:1, then every annotation drawn on
/// top. Because annotation geometry is stored in image-pixel space (bottom-left origin) and this
/// context is also pixel space with an identity CTM, no coordinate conversion is needed here.
func flatten(base: CGImage, annotations: [Annotation]) -> CGImage? {
    let width = base.width
    let height = base.height

    guard let ctx = makeFlattenContext(width: width, height: height, matching: base.colorSpace) else {
        return nil
    }

    ctx.interpolationQuality = .high
    ctx.draw(base, in: CGRect(x: 0, y: 0, width: width, height: height))
    AnnotationRenderer.render(annotations, in: ctx, base: base)
    return ctx.makeImage()
}

/// The bitmap the flatten composites into: the base image's own pixel dimensions, 8-bit
/// premultiplied RGBA, and — the part that is easy to get wrong — the base image's **own** colour
/// space wherever that is usable.
///
/// Hard-coding sRGB here silently clipped every wide-gamut capture. The capture path goes out of
/// its way to preserve the display's colour space (`config.colorSpaceName =
/// CGDisplayCopyColorSpace(displayID).name`), so a screenshot of a Display P3 screen arrives with
/// P3 primaries; compositing it into an sRGB context converts it on the way in, and every colour
/// outside the smaller gamut is squashed to the nearest one that fits. The saturated end of a
/// screenshot came out visibly duller than the screen it was taken from, and nothing downstream
/// could recover it — the flatten is where the pixels are decided.
///
/// Two guards on "usable", because a bitmap context is pickier than a `CGImage`:
///   • **RGB model only.** The layout below is `premultipliedLast` with three colour components;
///     `CGBitmapContext` rejects it for a grey or CMYK space. A screen capture is never either, but
///     `flatten` is a free function anyone can call, so the check is cheap insurance rather than a
///     hypothetical.
///   • **Fall back on refusal, don't fail.** Some RGB spaces are still not valid 8-bit bitmap
///     destinations (an extended-range one wants floating-point components), and there is no API
///     that answers "would this combination be accepted" other than trying it. So try the base's
///     space, and drop to sRGB only if `CGContext` actually says no — a slightly-off colour space
///     beats returning no image at all.
private func makeFlattenContext(width: Int, height: Int, matching space: CGColorSpace?) -> CGContext? {
    func context(_ space: CGColorSpace) -> CGContext? {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }

    if let space, space.model == .rgb, let ctx = context(space) { return ctx }
    if let sRGB = CGColorSpace(name: CGColorSpace.sRGB), let ctx = context(sRGB) { return ctx }
    return context(CGColorSpaceCreateDeviceRGB())
}

/// Everything an export needs, taken as one immutable value on the main thread so the expensive part
/// — the full-resolution recomposite and the PNG encode — can then run off it without the editor
/// freezing and without a concurrent edit racing the export.
///
/// `@unchecked Sendable` justification (the compiler can prove none of this, but it holds):
///   • `CGImage` is an immutable, thread-safe CoreFoundation type that simply predates `Sendable`.
///   • `annotations` is a `let` snapshot of the canvas array, copied on the main thread. The canvas
///     never mutates elements in place — every edit/undo/redo replaces the whole array (see
///     `CanvasView.setAnnotations`) — so this copy is frozen the moment it is taken.
///   • The one piece of genuinely mutable state reachable through it is a committed
///     `BlurAnnotation`'s `MosaicCache`, which the on-screen overlay and this export share *by
///     design*. That box is internally locked — see `MosaicCache`.
/// The value is handed off to exactly one consumer and never mutated afterwards by anyone.
struct ExportSnapshot: @unchecked Sendable {
    let base: CGImage
    let annotations: [Annotation]

    /// Full-resolution recomposite of the snapshot. Expensive (re-blits the base image and re-runs
    /// every annotation's draw) — call this off the main thread.
    func flattened() -> CGImage? {
        flatten(base: base, annotations: annotations)
    }
}
