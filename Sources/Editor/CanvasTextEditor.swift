import AppKit
import CoreText

/// The on-canvas field the text tool types into (issue #197).
///
/// **Why a real field on the picture and not a dialog.** The entire point of a caption tool is
/// seeing the words land where they will be baked: a sheet would show them beside the capture and
/// only reveal the result once it closed, which is how you end up nudging the same caption four
/// times. This is a plain `NSTextView` pinned over the spot on the canvas, set in the face, size,
/// colour and halo the committed annotation will carry.
///
/// It is a subview of the canvas — the scroll view's *document* view — so the scroll view's
/// magnification scales it exactly as it scales the image and the annotations. At 200% the field is
/// twice the size and still over the same pixels, with no zoom handling of its own; see
/// `CanvasView`'s coordinate-space header for why that falls out for free.
///
/// It owns no annotation state and knows nothing about history. `CanvasView` opens it, reads
/// `string` back and decides what that means for the undo stack, which is what keeps a half-typed
/// word from ever being something the history has heard of.
final class CanvasTextEditor: NSTextView {
    /// Esc — throw the session away. The only way out of the session the *field* decides; every
    /// other route (⌘↩, a click elsewhere, switching tools, an export) is the canvas's call, so
    /// there is no matching `onCommit` here.
    var onCancel: (() -> Void)?

    /// The corner the field grows from, in the canvas's view points. Kept because the canvas is not
    /// flipped: growing downward as lines are added means recomputing the frame's origin from a
    /// fixed *top* edge, which an autoresizing mask cannot express.
    ///
    /// A `var` set immediately after construction rather than a `let` taken by the initializer,
    /// because of how this class is built (see `init(anchorTopLeft:)`). Written once and never
    /// again — a session that wants a different anchor opens a new field.
    private var anchorTopLeft: NSPoint = .zero

    /// Width of the empty field, view points. An empty text view is zero-wide, so without a floor
    /// the framed box a user is meant to aim at would not exist until the first keystroke.
    private static let emptyWidth: CGFloat = 90

    /// Its own undo stack, deliberately not the canvas's.
    ///
    /// `NSResponder.undoManager` walks the responder chain, and this field's next responder is the
    /// canvas — which returns the annotation history's manager (`CanvasView.undoManager`). Without
    /// this override, `allowsUndo` would register every keystroke as a step in the *annotation*
    /// history: ⌘Z after committing a caption would replay the typing character by character
    /// instead of removing the caption, and the two stacks would interleave permanently.
    private let typingUndo = UndoManager()
    override var undoManager: UndoManager? { typingUndo }

    /// The text storage this field was built around, retained by hand.
    ///
    /// The TextKit chain owns *downward* only — storage → layout manager → container → view — and
    /// the back-references (`NSLayoutManager.textStorage`, `NSTextContainer.layoutManager`) are
    /// non-owning. Nothing the view holds therefore keeps the storage alive, so the field does.
    private var storage: NSTextStorage?

    /// - Parameter anchorTopLeft: where the caption's top-left corner sits, in canvas view points.
    ///
    /// The TextKit stack is assembled here rather than letting `NSTextView.init(frame:)` do it,
    /// because that convenience funnels into the designated `init(frame:textContainer:)` and a
    /// Swift subclass which does not implement *that* one traps at runtime the first time a field
    /// is opened — not at compile time, and not until the tool is actually used.
    convenience init(anchorTopLeft: NSPoint) {
        let storage = NSTextStorage()
        let layout = HaloLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        ))
        layout.addTextContainer(container)

        self.init(
            frame: NSRect(origin: .zero, size: NSSize(width: Self.emptyWidth, height: 1)),
            textContainer: container
        )
        self.storage = storage
        self.anchorTopLeft = anchorTopLeft

        isRichText = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        allowsUndo = true
        drawsBackground = false

        // Grow in both directions from a container that never wraps: a caption's line breaks are
        // the ones the user typed, not ones a container width imposed. `resizeToFit()` is what
        // turns the laid-out text back into a frame.
        isHorizontallyResizable = true
        isVerticallyResizable = true
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textContainer?.widthTracksTextView = false
        textContainer?.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // No line-fragment padding: the glyphs' own advance widths are the box, so that the
        // preview and `TextAnnotation` agree on where a line starts. `textContainerInset` is *not*
        // zero — `apply(style:pointsPerPixel:)` sets it to half a halo width and `resizeToFit()`
        // takes the same amount back off the frame's origin, which keeps the first glyph exactly
        // on the anchor while giving the rim somewhere to land that is not outside `bounds`.
        textContainer?.lineFragmentPadding = 0

        // The field is transparent over an arbitrary screenshot, so without a frame there is
        // nothing to tell the user where typing will land — least of all before the first
        // character. One hairline in the app's accent, which no annotation colour uses.
        wantsLayer = true
        layer?.borderWidth = 1
        layer?.cornerRadius = Theme.Radius.field
        layer?.borderColor = Theme.Color.accent.cgColor

        setAccessibilityIdentifier("editor.text.field")
        setAccessibilityLabel("Caption text")
    }

    /// Pass-through override of `NSTextView`'s designated initializer — see
    /// `init(anchorTopLeft:)` for why it has to exist.
    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - Style

    /// The point size the field is currently set in — `AnnotationStyle.fontSize` converted out of
    /// image pixels. Kept because `resizeToFit()` needs the halo width derived from it, and it is
    /// the one number that has to survive between a style change and the next keystroke.
    private(set) var pointSize: CGFloat = Theme.TextSize.medium

    /// Half of this is how far the rim reaches outside the letterforms.
    private var haloWidth: CGFloat { TextAnnotation.haloWidth(forTypeSize: pointSize) }

    /// How much room beyond the text the frame has to hold, on each side, for the rim to fit
    /// inside `bounds` — see `apply(style:pointsPerPixel:)` for why it is a whole point.
    private var haloPadding: CGFloat { (haloWidth / 2).rounded(.up) }

    /// Dresses the field — and anything already typed into it — as the committed annotation will
    /// look.
    ///
    /// Called on open and again whenever the toolbar's colour or size changes mid-session, so the
    /// preview keeps up with the choice rather than only showing it after a commit.
    ///
    /// - Parameters:
    ///   - style: the same value `CanvasView.currentStyle` will build the annotation from.
    ///   - pointsPerPixel: the canvas's pixel→point factor. `AnnotationStyle.fontSize` is in image
    ///     pixels (it has to be — it is baked into the export at native resolution), and this view
    ///     lives in view points, so the conversion happens exactly here.
    func apply(style: AnnotationStyle, pointsPerPixel: CGFloat) {
        pointSize = max(style.fontSize * pointsPerPixel, 1)
        let ink = NSColor(cgColor: style.color) ?? .labelColor

        // The halo is painted by the layout manager, one pass *under* the glyph fill, from the same
        // two rules the committed annotation uses — see `HaloLayoutManager` for why it cannot be a
        // text attribute (issue #210).
        if let halo = layoutManager as? HaloLayoutManager {
            halo.haloColor = TextAnnotation.haloColor(forInk: style.color)
            halo.haloWidth = haloWidth
        }
        // Room for the outer half of that rim on all four sides. Without it the view's own bounds
        // clip the rim off the first glyph, the last glyph and the ascenders — the frame is sized
        // to the text's advance widths, and the halo lies outside them by definition.
        //
        // Rounded up to a whole point on purpose. `NSTextView` derives `textContainerOrigin` from
        // this and *truncates* it, so a fractional inset would put the glyphs half a point off the
        // anchor `resizeToFit()` subtracts the untruncated value from — measured 3.52 in, 3.0 back
        // out. A whole number leaves nothing to truncate.
        textContainerInset = NSSize(width: haloPadding, height: haloPadding)

        let attributes: [NSAttributedString.Key: Any] = [
            .font: TextAnnotation.font(ofSize: pointSize) as NSFont,
            .foregroundColor: ink,
        ]
        typingAttributes = attributes
        if let textStorage, textStorage.length > 0 {
            textStorage.setAttributes(attributes, range: NSRange(location: 0, length: textStorage.length))
        }
        insertionPointColor = ink
        resizeToFit()
    }

    // MARK: - Sizing

    override func didChangeText() {
        super.didChangeText()
        resizeToFit()
    }

    /// Re-frames the field around whatever the text now occupies, keeping the anchored top-left
    /// corner fixed.
    ///
    /// `usedRect(for:)` after an explicit `ensureLayout` — asking for the used rect before layout
    /// has run returns the previous size, which would leave the box a keystroke behind the text.
    func resizeToFit() {
        guard let layoutManager, let textContainer else { return }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        // What the glyphs occupy, plus the halo's breathing room on each side. The inset is the
        // reason the origin is shifted below rather than taken straight from the anchor: the anchor
        // is where the *text* starts, and the text starts one inset in from the frame.
        let inset = textContainerInset
        let width = max(used.width + inset.width * 2, Self.emptyWidth)
        let height = max(used.height, 1) + inset.height * 2
        frame = NSRect(
            x: anchorTopLeft.x - inset.width,
            y: anchorTopLeft.y + inset.height - height,
            width: width,
            height: height
        )
    }

    // MARK: - Escape

    /// Esc discards the session — and, just as importantly, is **consumed here** so it never
    /// reaches `EditorWindow`, which reads an unclaimed Esc as "close the editor" (issue #122).
    /// Abandoning a caption and throwing away the whole capture are very different intentions to
    /// have on the same key.
    ///
    /// Two entry points for the one gesture, the same belt-and-braces `EditorWindow` itself uses:
    /// AppKit's own `performKeyEquivalent` special-cases an unclaimed Escape into a
    /// `cancelOperation:` action sent from the first responder, and the standard key bindings map
    /// the raw key down to the same selector — but which of the two arrives first is not something
    /// this codebase can verify from the outside, so both are handled and either one ends the
    /// session.
    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
            return
        }
        super.keyDown(with: event)
    }
}

// MARK: - The halo

/// The layout manager behind `CanvasTextEditor`, whose only job is to paint each glyph's legibility
/// halo **under** the ink (issue #210).
///
/// `TextAnnotation.draw(in:)` strokes the glyph outlines first and fills them second, and that order
/// is the whole trick: the stroke is centred on the outline, so filling afterwards paints the inner
/// half back over and leaves only the outer half standing as a rim. The letterforms keep their
/// designed weight.
///
/// **No text attribute can ask for that order.** `.strokeWidth` maps onto Core Graphics' text
/// drawing modes, and the only one of those that both fills and strokes strokes *after* filling —
/// so the halo lands on top of the ink. At `AnnotationStyle.textHaloRatio` (16 % of the point size)
/// half the rim falls inside the letterform, which is wider than a bold stem at every size the tool
/// offers: the field previewed a red caption as a washed-out outline and only turned it into real
/// text on commit. That is what this subclass exists to undo, and why the halo is a drawing pass
/// rather than an attribute.
///
/// `showCGGlyphs(...)` is the documented primitive every glyph AppKit paints goes through, and it
/// hands over a context *already configured* with the applied font, the text matrix and the fill
/// colour — including whatever face Core Text substituted for a run the caption font has no
/// coverage for (emoji, CJK). Stroking there and letting `super` fill afterwards is therefore the
/// same two passes, in the same order, over the same geometry as the export path: the preview and
/// the flattened PNG agree by construction rather than by two implementations being kept in step.
///
/// The halo pass builds glyph **outlines** and strokes them, exactly as `TextAnnotation.glyphPath()`
/// does, rather than asking for the `.stroke` text drawing mode and re-drawing the same glyphs.
/// That is a measured decision, not a stylistic one: `CTFontDrawGlyphs` **ignores** the text drawing
/// mode on macOS 26 — the stroke pass produced not a thin rim but no pixels at all, while the
/// outline route came out with a rim covering as many pixels as the ink itself.
///
/// The other alternative, considered and rejected, was a zero-offset `NSShadow` in the halo colour:
/// cheap and always legible, but a blur rather than a rim, so it would only have traded one
/// preview-versus-export difference for another.
private final class HaloLayoutManager: NSLayoutManager {
    /// Rim colour and thickness (view points), or `nil` / `0` for no halo at all. Both are set by
    /// `CanvasTextEditor.apply(style:pointsPerPixel:)` from `TextAnnotation`'s own rules, so there
    /// is one definition of the halo in the app and not two.
    var haloColor: CGColor?
    var haloWidth: CGFloat = 0

    override func showCGGlyphs(
        _ glyphs: UnsafePointer<CGGlyph>,
        positions: UnsafePointer<CGPoint>,
        count glyphCount: Int,
        font: NSFont,
        textMatrix: CGAffineTransform,
        attributes: [NSAttributedString.Key: Any],
        in context: CGContext
    ) {
        if let haloColor, haloWidth > 0, glyphCount > 0,
           let path = outline(of: glyphs, at: positions, count: glyphCount,
                              font: font, textMatrix: textMatrix) {
            context.saveGState()
            context.addPath(path)
            context.setLineWidth(haloWidth)
            context.setLineJoin(.round)
            context.setLineCap(.round)
            context.setStrokeColor(haloColor)
            context.strokePath()
            context.restoreGState()
        }
        // Font smoothing off for the ink, so the fill matches the export's. The export fills glyph
        // outlines through Core Graphics, which applies no stem darkening; AppKit's text rasterizer
        // does, on any surface that is not retina. Measured on a 1× surface: with smoothing on, the
        // preview's rim covered 3721 pixels against the export's 4464, the fatter glyphs having
        // eaten into it — with it off, 4438, which is the same rim to within a percent.
        context.setAllowsFontSmoothing(false)
        super.showCGGlyphs(
            glyphs,
            positions: positions,
            count: glyphCount,
            font: font,
            textMatrix: textMatrix,
            attributes: attributes,
            in: context
        )
    }

    /// The run's glyphs as one path in the context's own user space.
    ///
    /// `textMatrix` is the transform from text space to user space — the flip an `NSTextView`'s
    /// drawing needs — and each glyph's position replaces its translation, because that is exactly
    /// what Quartz does with it: the header for `showCGGlyphs` says the matrix's `tx`/`ty` are
    /// ignored and overridden by the glyph positions. Reusing it rather than assuming an unflipped
    /// space is what keeps the rim on the letterforms instead of upside down beside them.
    ///
    /// `font` rather than the attributes' font, for the same reason `TextAnnotation` reads each
    /// run's own face: glyph ids are indices into one specific face, so drawing a substituted run's
    /// glyphs with the caption font would produce unrelated shapes rather than slightly wrong ones.
    private func outline(
        of glyphs: UnsafePointer<CGGlyph>,
        at positions: UnsafePointer<CGPoint>,
        count glyphCount: Int,
        font: NSFont,
        textMatrix: CGAffineTransform
    ) -> CGPath? {
        let face = font as CTFont
        let path = CGMutablePath()
        for index in 0..<glyphCount {
            guard let glyph = CTFontCreatePathForGlyph(face, glyphs[index], nil) else { continue }
            var placement = textMatrix
            placement.tx = positions[index].x
            placement.ty = positions[index].y
            path.addPath(glyph, transform: placement)
        }
        return path.isEmpty ? nil : path
    }
}
