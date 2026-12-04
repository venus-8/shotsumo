import CoreGraphics
import CoreText
import Foundation

/// A caption typed straight onto the capture (issue #197).
///
/// Unlike the four drag-drawn shapes this one is *placed* by a click and then typed into on the
/// canvas — `CanvasTextEditor` is the field the user types in and `CanvasView` owns the session
/// around it. What is stored here is only the committed result: where the block starts, what it
/// says, and the style it was typed in. Nothing about the editing state survives into an
/// annotation, which is what lets an export be taken at any moment without knowing whether anyone
/// was mid-word.
///
/// **Legibility is the design problem here, not the typography.** Flat coloured text over an
/// arbitrary screenshot is unreadable a good half of the time — red on a dark terminal, ink on a
/// photo, amber on white — and a caption nobody can read is worse than no caption. Every glyph is
/// therefore stroked with a contrasting halo *before* it is filled, so the letterforms keep their
/// designed weight and gain a rim that separates them from whatever is behind them. The obvious
/// alternative, a filled plate behind the text, also solves the contrast but hides the pixels the
/// caption is pointing at — the opposite of what an annotation is for.
///
/// Core Text and Core Graphics only, no AppKit: `draw(in:)` runs on a background thread during an
/// export (`EditorWindowController.runExport`), which rules out any AppKit drawing API.
struct TextAnnotation: Annotation, Equatable {
    /// **Top-left** of the text block, image-pixel space — so, this being a bottom-left origin
    /// space, the largest y the block occupies. Top-left rather than the first baseline because
    /// that is the corner the user points at when placing the caption, and the corner the editing
    /// field's frame is pinned to, so the preview and the committed annotation start in the same
    /// place.
    var origin: CGPoint
    /// May contain newlines; each becomes its own line, laid out top-down from `origin`.
    var string: String
    var color: CGColor
    /// Image pixels, not points — the same absolute space `AnnotationStyle.lineWidth` is in, so a
    /// caption is the same size relative to the picture at any zoom and in any export.
    var fontSize: CGFloat

    init(origin: CGPoint, string: String, style: AnnotationStyle = .default) {
        self.origin = origin
        self.string = string
        self.color = style.color
        self.fontSize = style.fontSize
    }

    /// Nothing worth keeping. A session that ends on this removes the caption instead of storing an
    /// invisible one — which is both how an existing caption is deleted and what stops a stray
    /// click on the canvas from leaving something in the history that cannot be seen or found.
    var isEmpty: Bool { string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func draw(in ctx: CGContext) {
        guard !isEmpty, let path = glyphPath() else { return }

        ctx.saveGState()
        // Halo first, ink second, and that order is the whole trick: stroking centres the line on
        // the glyph outline, so half of it falls *inside* the letter. Filling afterwards paints
        // that half back over in the ink colour, leaving only the outer half standing as a rim —
        // which is why the letterforms come out at their designed weight rather than fattened by
        // the halo or thinned by it.
        ctx.addPath(path)
        ctx.setLineWidth(haloWidth)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        ctx.setStrokeColor(haloColor)
        ctx.strokePath()

        ctx.addPath(path)
        ctx.setFillColor(color)
        ctx.fillPath()
        ctx.restoreGState()
    }

    /// Typographic box widened by the halo's outer half plus a full em of slack.
    ///
    /// Deliberately loose, per the protocol's contract: typographic bounds describe advance widths
    /// and font metrics, not the ink — a descender, an accent or a glyph that overshoots its
    /// em box all paint outside them, and the halo then pushes another `haloWidth / 2` past that.
    /// Erring wide costs a few repainted pixels; erring narrow leaves a trail behind a caption
    /// being dragged. Measuring the real path bounds instead would be exact but would mean building
    /// every glyph outline on each of the ~100 invalidation queries a drag makes.
    var pixelBounds: CGRect { hitBounds.insetBy(dx: -fontSize, dy: -fontSize) }

    /// What the caption *visibly* occupies: the typographic box plus the halo, and no more.
    ///
    /// Split out from `pixelBounds` because the two want opposite errors. Invalidation must never
    /// be too small, so `pixelBounds` adds a full em on top of this. Hit-testing must never be too
    /// large, or clicking beside a caption to start a second one would re-open the first instead —
    /// and an em of slack at the large type size is over 68 pixels of dead zone in every direction.
    var hitBounds: CGRect {
        guard !isEmpty else { return CGRect(origin: origin, size: .zero) }
        return Self.layout(string, origin: origin, fontSize: fontSize).box
            .insetBy(dx: -haloWidth, dy: -haloWidth)
    }

    // MARK: - Style

    /// Halo thickness, image pixels. Proportional to the type size so a small caption is not
    /// swallowed by its own rim and a large one still gets a rim that reads.
    private var haloWidth: CGFloat { Self.haloWidth(forTypeSize: fontSize) }

    // The two halo rules below are `static` rather than private computed properties because the
    // editing field has to paint the **same** rim (`CanvasTextEditor`): a preview whose halo were
    // derived separately would change colour or weight the instant the caption committed, which is
    // the one thing a live preview may not do. One rule, two callers (issue #210).

    /// Halo thickness for type at `size`, in whatever unit `size` is in — image pixels for an
    /// annotation on its way into the export, view points for the field being typed into.
    static func haloWidth(forTypeSize size: CGFloat) -> CGFloat {
        size * AnnotationStyle.textHaloRatio
    }

    /// The halo contrasts with the **ink**, not with the screenshot.
    ///
    /// That is the point worth being explicit about: what sits behind a caption is arbitrary and
    /// unknowable — the same annotation can land on a white document and a black terminal in the
    /// same capture — so no single halo colour can be chosen against the background. A rim chosen
    /// against the *ink* always separates the letterforms from whatever is there, because one of
    /// the two tones is guaranteed to differ from any given pixel.
    ///
    /// Rec. 709 luma over the **gamma-encoded** sRGB components rather than linearized ones: this
    /// is a perceptual light/dark judgement, which the encoded values already approximate, and the
    /// result is a threshold rather than a measurement. Four of the five palette colours land dark
    /// and take the light rim; amber is light and takes the near-black one.
    static func haloColor(forInk ink: CGColor) -> CGColor {
        guard let parts = ink.components, parts.count >= 3 else {
            return Theme.Annotation.textHaloLightCG
        }
        let luma = 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2]
        return luma > 0.6 ? Theme.Annotation.textHaloDarkCG : Theme.Annotation.textHaloLightCG
    }

    private var haloColor: CGColor { Self.haloColor(forInk: color) }

    /// The face captions are set in, at `size` **image pixels**.
    ///
    /// Internal rather than private because the editing field has to set itself in the same face
    /// for the preview to mean anything (`CanvasTextEditor`), and `CTFont` is toll-free bridged
    /// with `NSFont`, so one resolution serves both sides.
    ///
    /// System UI font, bumped to bold via traits when possible — a caption competes with
    /// screenshot content, so it needs more weight than body text.
    static func font(ofSize size: CGFloat) -> CTFont {
        guard let ui = CTFontCreateUIFontForLanguage(.system, size, nil) else {
            return CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        }
        let bold = CTFontCreateCopyWithSymbolicTraits(
            ui, size, nil,
            CTFontSymbolicTraits(rawValue: CTFontSymbolicTraits.traitBold.rawValue),
            CTFontSymbolicTraits(rawValue: CTFontSymbolicTraits.traitBold.rawValue)
        )
        return bold ?? ui
    }

    // MARK: - Layout

    /// Where every line sits, in image-pixel space. One source of geometry for both the drawn path
    /// and the invalidation box, so the two can never drift apart.
    private struct LaidOutText {
        let lines: [(line: CTLine, baseline: CGPoint)]
        /// Union of the line boxes — typographic, so it accounts for neither the halo nor any ink
        /// that overshoots the font metrics. `pixelBounds` is what adds the slack for both.
        let box: CGRect
    }

    private static func layout(_ string: String, origin: CGPoint, fontSize: CGFloat) -> LaidOutText {
        let font = font(ofSize: fontSize)
        let ascent = CTFontGetAscent(font)
        let descent = CTFontGetDescent(font)
        // Line height from the face's own metrics rather than a made-up multiple, so a two-line
        // caption is spaced the way the field the user typed it into spaced it (`NSLayoutManager`
        // derives its default line height from the same three numbers).
        let lineHeight = ascent + descent + CTFontGetLeading(font)

        let paragraphs = string.components(separatedBy: "\n")
        var lines: [(line: CTLine, baseline: CGPoint)] = []
        var widest: CGFloat = 0

        for (index, text) in paragraphs.enumerated() {
            let attributes = [kCTFontAttributeName: font] as CFDictionary
            guard let attributed = CFAttributedStringCreate(
                kCFAllocatorDefault,
                text as CFString,
                attributes
            ) else { continue }
            let line = CTLineCreateWithAttributedString(attributed)
            widest = max(widest, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
            lines.append((
                line,
                CGPoint(x: origin.x, y: origin.y - ascent - CGFloat(index) * lineHeight)
            ))
        }

        let height = CGFloat(paragraphs.count) * lineHeight
        return LaidOutText(
            lines: lines,
            box: CGRect(x: origin.x, y: origin.y - height, width: widest, height: height)
        )
    }

    // MARK: - Glyph outlines

    /// Every glyph of every line as one path, already positioned in image-pixel space.
    ///
    /// Outlines rather than `CTLineDraw` because the halo needs the same shape stroked and then
    /// filled, and a path is the only way to be certain both passes describe exactly the same
    /// geometry — a text-drawing-mode trick would leave that to whatever `CTLineDraw` happens to
    /// honour, on a code path that also has to produce byte-identical output on the export thread.
    private func glyphPath() -> CGPath? {
        let laid = Self.layout(string, origin: origin, fontSize: fontSize)
        let path = CGMutablePath()
        for (line, baseline) in laid.lines {
            let runs = CTLineGetGlyphRuns(line)
            for index in 0..<CFArrayGetCount(runs) {
                // `CFArrayGetValueAtIndex` + `unsafeBitCast` rather than bridging the array to
                // `[CTRun]`: the bridge round-trips through `Any`, and what has to come back out
                // intact is each run's **own** font. Glyph ids are indices into a specific face, so
                // a run that Core Text handed to a substituted fallback (emoji, CJK, anything the
                // system font has no coverage for) drawn with our font would produce not slightly
                // wrong glyphs but entirely unrelated ones.
                let run = unsafeBitCast(CFArrayGetValueAtIndex(runs, index), to: CTRun.self)
                append(run, baseline: baseline, to: path)
            }
        }
        return path.isEmpty ? nil : path
    }

    private func append(_ run: CTRun, baseline: CGPoint, to path: CGMutablePath) {
        let count = CTRunGetGlyphCount(run)
        guard count > 0, let font = Self.font(of: run) else { return }

        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        // A zero-length range means "the whole run" in Core Text's buffer-filling calls.
        CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
        CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)

        for index in 0..<count {
            guard let glyph = CTFontCreatePathForGlyph(font, glyphs[index], nil) else { continue }
            // Run positions are relative to the line's origin, which is the baseline point.
            path.addPath(glyph, transform: CGAffineTransform(
                translationX: baseline.x + positions[index].x,
                y: baseline.y + positions[index].y
            ))
        }
    }

    /// The face a run was actually typeset in, read straight out of the run's attribute dictionary
    /// through the C API. Going through `NSDictionary` instead would put the value through the
    /// `CTFont`/`NSFont` toll-free bridge, where a conditional cast back to `CTFont` is not
    /// guaranteed to survive — and silently losing the fallback face is exactly the failure the
    /// comment in `glyphPath()` describes.
    private static func font(of run: CTRun) -> CTFont? {
        let attributes = CTRunGetAttributes(run)
        let key = Unmanaged.passUnretained(kCTFontAttributeName).toOpaque()
        guard let value = CFDictionaryGetValue(attributes, key) else { return nil }
        return unsafeBitCast(value, to: CTFont.self)
    }
}
