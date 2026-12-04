import AppKit
import CoreGraphics

/// The annotation tools exposed by the editor's tool picker.
///
/// `.spotlight` and `.step` are appended AFTER `.blur` rather than in some more natural reading
/// order, and that placement is load-bearing: `SettingsStore.lastUsedTool` persists this enum's raw
/// value, so inserting a case earlier in the list would silently reassign every later case's raw
/// value and change what tool a returning user's stored index resolves to.
enum Tool: Int, CaseIterable {
    case rectangle
    case ellipse
    case arrow
    /// Placed by a click and typed into on the canvas, not dragged out — see `isDragTool`.
    case text
    case blur
    /// Dims the whole capture and leaves the drawn region bright (issue #261). Appended after
    /// `.blur` — see the raw-value note above.
    case spotlight
    /// Drops a numbered badge wherever it is clicked (issue #264). Appended after `.spotlight` —
    /// see the raw-value note above.
    case step

    var title: String {
        switch self {
        case .rectangle: return "Rectangle"
        case .ellipse: return "Ellipse"
        case .arrow: return "Arrow"
        case .text: return "Text"
        case .blur: return "Pixelate"
        case .spotlight: return "Spotlight"
        case .step: return "Step"
        }
    }

    /// Hover tooltip — slightly more descriptive than the short title.
    var toolTip: String {
        switch self {
        case .rectangle: return "Rectangle"
        case .ellipse: return "Ellipse"
        case .arrow: return "Arrow"
        case .text: return "Text — click to caption, drag to move"
        case .blur: return "Pixelate — redact a region (mosaic blur)"
        case .spotlight: return "Spotlight — dim everything outside the region"
        case .step: return "Step — numbered badge, click to place"
        }
    }

    /// Toolbar glyph. Pixelate uses a custom mosaic icon (SF “apps grid” was unreadable as blur).
    /// Spotlight and step use real SF Symbols — a bright-region-on-dark-field glyph and a literal
    /// numbered circle read clearly at toolbar size with no custom drawing needed.
    func toolbarImage() -> NSImage {
        switch self {
        case .rectangle:
            return ToolbarIcons.system("rectangle", accessibilityDescription: toolTip)
        case .ellipse:
            return ToolbarIcons.system("circle", accessibilityDescription: toolTip)
        case .arrow:
            return ToolbarIcons.system("arrow.up.right", accessibilityDescription: toolTip)
        case .text:
            return ToolbarIcons.system("textformat", accessibilityDescription: toolTip)
        case .blur:
            return ToolbarIcons.pixelate(accessibilityDescription: toolTip)
        case .spotlight:
            return ToolbarIcons.system("rays", accessibilityDescription: toolTip)
        case .step:
            return ToolbarIcons.system("1.circle", accessibilityDescription: toolTip)
        }
    }

    /// Whether this tool is a ShotSumo Pro feature (issue #344 — the freemium split). Markup —
    /// `.rectangle`, `.ellipse`, `.arrow`, `.text` — is free forever; `.blur`, `.spotlight` and
    /// `.step` are what the subscription buys. Spelled out as its own `switch` rather than a
    /// raw-value range so adding a case here is a compile-time decision, not a silent inheritance
    /// of whatever the last case in the list happened to be — see `proFeature` below for the
    /// matching mapping `EditorAccess` actually gates on.
    var isPro: Bool {
        switch self {
        case .rectangle, .ellipse, .arrow, .text:
            return false
        case .blur, .spotlight, .step:
            return true
        }
    }

    /// The `ProFeature` this tool unlocks, or `nil` for a free tool that has nothing to check —
    /// free tools never call `EditorAccess` at all. Kept as its own `switch`, alongside `isPro`
    /// rather than derived from it, so the toolbar's lock chrome and `isPro`'s own test both read
    /// as independent statements of the same decision.
    var proFeature: ProFeature? {
        switch self {
        case .rectangle, .ellipse, .arrow, .text:
            return nil
        case .blur:
            return .pixelate
        case .spotlight:
            return .spotlight
        case .step:
            return .step
        }
    }

    /// Whether the tool produces its annotation by dragging a shape out of the canvas.
    ///
    /// Every tool but `.text` does, and their whole interaction is press → drag → commit (`.step`
    /// included: see `placesOnClick` for how a plain click still gets a badge out of a drag tool).
    /// `.text` does not: a click places a caption and the words arrive afterwards, from the
    /// keyboard, so `CanvasView` routes its mouse events to an editing session instead and never
    /// asks this tool to make an annotation. Asking the tool rather than testing `self == .text` at
    /// each of those branches keeps the question where the answer belongs.
    var isDragTool: Bool { self != .text }

    /// Whether a press with no drag still produces an annotation. A shape needs a real drag to have
    /// any size at all; a badge is placed, and its whole gesture can be one click.
    var placesOnClick: Bool { self == .step }

    /// Builds an annotation from a drag (both points already in image-pixel space).
    /// Rect/ellipse/blur/spotlight are normalized to a positive frame regardless of drag direction.
    /// Vector shapes receive the current style; blur ignores colour/stroke entirely, and spotlight
    /// uses it only for its optional outline (issue #279) — never for the dim itself.
    ///
    /// - Parameter stepNumber: the badge number to use if this tool places one (`.step`); the
    ///   caller owns it because it depends on the document (how many badges already exist), not on
    ///   the drag. Every other case ignores it.
    /// - Parameter spotlightBorder: whether a spotlight this tool places (`.spotlight`) gets an
    ///   outline (issue #279); the caller owns it because it depends on `SettingsStore` at the
    ///   moment of creation, not on the drag — the same "document, not drag" reasoning as
    ///   `stepNumber` above, for a different kind of value. Every other case ignores it.
    ///
    /// `nil` for `.text`, which has no drag to build from. Returning nothing is the honest answer
    /// and the safe one — an empty caption manufactured here to keep the signature total is exactly
    /// the kind of value a stray caller would commit to the history, where it would be invisible
    /// and unfindable.
    func makeAnnotation(
        from start: CGPoint,
        to end: CGPoint,
        style: AnnotationStyle,
        stepNumber: Int,
        spotlightBorder: Bool
    ) -> Annotation? {
        switch self {
        case .rectangle:
            return RectangleAnnotation(rect: Tool.normalizedRect(start, end), style: style)
        case .ellipse:
            return EllipseAnnotation(rect: Tool.normalizedRect(start, end), style: style)
        case .arrow:
            return ArrowAnnotation(start: start, end: end, style: style)
        case .text:
            return nil
        case .blur:
            return BlurAnnotation(rect: Tool.normalizedRect(start, end))
        case .spotlight:
            return SpotlightAnnotation(
                rect: Tool.normalizedRect(start, end),
                style: style,
                showsBorder: spotlightBorder
            )
        case .step:
            // Centred on the CURRENT point, not `start`: the badge follows the cursor while the
            // mouse is down and lands where it is released, exactly like a drag tool that happens
            // to have a fixed size.
            return StepAnnotation(center: end, number: stepNumber, style: style)
        }
    }

    private static func normalizedRect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(a.x - b.x),
            height: abs(a.y - b.y)
        )
    }

    /// Applies the Shift-constrain convention for this tool, given a drag in image-pixel space:
    /// square/circle for the rect-based tools (side = dominant axis, direction preserved), and a
    /// 45°-snapped endpoint (length preserved) for the arrow. Returns `end` unchanged when there is
    /// nothing to constrain (`.text`, which has no second point, and `.step`, whose badge has no
    /// shape for Shift to constrain).
    func constrainedEnd(from start: CGPoint, to end: CGPoint) -> CGPoint {
        switch self {
        case .rectangle, .ellipse, .blur, .spotlight:
            let dx = end.x - start.x
            let dy = end.y - start.y
            let side = max(abs(dx), abs(dy))
            return CGPoint(x: start.x + (dx < 0 ? -side : side),
                           y: start.y + (dy < 0 ? -side : side))
        case .arrow:
            let dx = end.x - start.x
            let dy = end.y - start.y
            let length = hypot(dx, dy)
            guard length > 0 else { return end }
            let step = CGFloat.pi / 4
            let snapped = (atan2(dy, dx) / step).rounded() * step
            return CGPoint(x: start.x + length * cos(snapped),
                           y: start.y + length * sin(snapped))
        case .text:
            // A caption has no second point to constrain — Shift while dragging one just moves it.
            return end
        case .step:
            // A badge has one point (its centre) and no shape to constrain — Shift changes nothing.
            return end
        }
    }
}
