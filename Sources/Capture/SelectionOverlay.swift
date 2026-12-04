import AppKit
import os

// MARK: - Vocabulary

/// What the overlay is asking the user for.
enum OverlayMode: Sendable, Equatable {
    /// Drag a rectangle. The result is cropped out of the frozen frame.
    case region
    /// Click a window. The result is captured from that window in isolation.
    case window
}

/// One candidate in window-pick mode, flattened into a `Sendable` value.
///
/// Deliberately **not** an `SCWindow`: that is a non-`Sendable` class, and the picker runs on the
/// main actor while the capture runs off it. Carrying the `windowID` across and re-resolving the
/// `SCWindow` from a fresh `SCShareableContent` snapshot afterwards is both concurrency-clean and
/// what we want anyway — by then the overlay is gone, so the snapshot reflects reality.
struct PickableWindow: Sendable, Equatable {
    let windowID: CGWindowID
    /// **AppKit global points**, already converted from `SCWindow.frame` (which is CoreGraphics
    /// global — see `CaptureGeometry`).
    let frame: CGRect
    let appName: String
    let title: String?
}

/// Why an interactive capture produced no image. Logged verbatim so a bug report from another
/// machine can be read off the log alone.
enum CaptureCancelReason: String, Sendable {
    case escape
    case rightClick
    case clickWithoutDrag
    case noDisplays
    case noWindowUnderCursor
}

/// What the user wants done with a capture once it commits (issue #324; extended to window-pick by
/// issue #342).
///
/// `.editor` is what Return, the keypad's Enter and a double-click/click have always meant — open
/// the annotation editor on the result. `.copy`/`.save` are the two shortcuts that finish the
/// capture on the spot instead: no editor window opens, and `AppController` sends the flattened
/// image straight to the pasteboard or the output folder. Carried on `SelectionOutcome.region` and
/// `SelectionOutcome.window` rather than decided after the fact, so there is exactly one place per
/// mode — `SelectionOverlayView.commitPendingSelection(intent:)` for region,
/// `SelectionOverlayController.commitHoveredWindow(intent:)` for window-pick — that turns a key or
/// a click into "the capture is done, and here is what to do with it."
enum CaptureIntent: Sendable, Equatable { case editor, copy, save }

/// Result of one overlay session.
enum SelectionOutcome: Sendable {
    /// `selectionInScreenPoints` is in the selected display's **local point space** (origin at that
    /// display's bottom-left, y up) — i.e. exactly the overlay view's own coordinates.
    case region(displayID: CGDirectDisplayID, selectionInScreenPoints: CGRect, intent: CaptureIntent)
    case window(PickableWindow, intent: CaptureIntent)
    case cancelled(CaptureCancelReason)
}

// MARK: - Window

/// Full-screen, opaque, borderless overlay window — one per display.
///
/// Opaque rather than transparent because of the freeze-frame design: the window *is* the picture
/// of the screen, so there is nothing underneath worth compositing against, and an opaque window
/// is both cheaper to composite and immune to the desktop changing behind it mid-selection.
final class SelectionOverlayWindow: NSWindow {
    /// A borderless window refuses key status by default, which would mean `keyDown(with:)` — and
    /// therefore Esc — never reaches the overlay view at all.
    override var canBecomeKey: Bool { true }

    /// ShotSumo is an `LSUIElement` accessory app and normally has no main window. Allowing this
    /// one to become main as well keeps AppKit from bouncing main-window status to another app's
    /// window while the overlay is up.
    override var canBecomeMain: Bool { true }
}

// MARK: - View

/// Draws one display's frozen frame with a scrim over it, un-dims the current selection (or the
/// hovered window), and owns the mouse/keyboard interaction on that display.
///
/// Not flipped, matching `CanvasView`: with the window's frame equal to `NSScreen.frame`, an
/// unflipped view's coordinates *are* that screen's local point space, so no conversion is needed
/// between what the mouse reports and what `CaptureGeometry.cropRect` expects.
@MainActor
final class SelectionOverlayView: NSView {

    /// Below this much movement (points) a drag is treated as a stray click, not a selection.
    /// Matches `CanvasView`'s equivalent guard in spirit; a couple of points is enough to absorb
    /// the jitter of a physical click without swallowing a deliberate tiny selection.
    private static let minimumDragDistance: CGFloat = 4

    /// What the overlay is telling the user about the current highlight.
    ///
    /// Two shapes, not one string, because the two modes draw different things: window-pick keeps
    /// the original dark pill under the window it is offering, while a region drag gets the accent
    /// size badge above its top-left corner (issue #259). Modelling it as a value also keeps the
    /// dirty-rect comparison in `update(highlight:readout:)` honest — a caption that only differs
    /// in its ⌥ state still has to repaint.
    private enum Readout: Equatable {
        case none
        /// Window-pick mode: app name and approximate size, in the pre-#259 scrim pill.
        case window(String)
        /// Region mode: the delivered size in device pixels, and the same size in points.
        case size(pixels: CGSize, points: CGSize)
    }

    /// What the pointer is doing to this display's region selection (issue #322).
    ///
    /// The rectangle itself is deliberately **not** carried in here: it stays in `highlight`, the
    /// one value both modes draw and the only one `update(highlight:readout:)` is allowed to move.
    /// Duplicating it into the state machine would give the view two answers to "what is selected"
    /// that a single missed assignment could silently disagree on, and `draw(_:)` would have to
    /// pick one. This enum answers only "what is the pointer doing", and `hasPendingSelection`
    /// reads the two together as one fact.
    ///
    /// `.drawing` is the exception that earns its keep: it carries `previous`, the phase-two
    /// selection the new marquee is replacing. A press outside an existing rectangle has to be
    /// undoable when it turns out to have been a stray click rather than the start of a drag, and
    /// once `highlight` starts tracking the new marquee there is nowhere else that value can live.
    private enum Phase: Equatable {
        /// Phase one, nothing selected: waiting for the press that starts a marquee.
        case idle
        /// Phase one, mid-marquee. `anchor` is the press point.
        case drawing(anchor: CGPoint, previous: CGRect?)
        /// Phase two, at rest: the rectangle is on screen with its grips, waiting for Return.
        case adjusting
        /// Phase two, dragging a grip. The handle is re-adopted from every resize — see
        /// `SelectionAdjustment.Resize`.
        case resizing(handle: SelectionHandle)
        /// Phase two, dragging the rectangle itself. `grabOffset` is where inside the rectangle the
        /// press landed, held fixed for the whole gesture so a rectangle pushed against a display
        /// border slides back out from under the pointer instead of drifting away from it.
        case moving(grabOffset: CGSize)
    }

    private let frozen: FrozenScreen
    private let mode: OverlayMode

    /// Rect drawn un-dimmed, in view points. `nil` → the whole screen is scrimmed.
    private var highlight: CGRect?
    /// What is drawn next to `highlight`.
    private var readout: Readout = .none
    /// Whether ⌥ is down right now — reveals the point size beside the pixel size (issue #259).
    private var optionHeld = false
    /// Region mode's state machine. Always `.idle` in window-pick mode, which has no phases.
    private var phase: Phase = .idle
    private var trackingArea: NSTrackingArea?

    // The controller owns every piece of cross-display state; the view only reports.
    var onSelectionCommitted: ((CGRect, CaptureIntent) -> Void)?
    var onHoverMoved: ((CGPoint) -> Void)?
    var onWindowPicked: (() -> Void)?
    var onCancel: ((CaptureCancelReason) -> Void)?
    /// Reported after the ratio menu closes, so the controller can repaint every display's badge —
    /// the lock is one piece of cross-display state like all the others.
    var onRatioLockChanged: (() -> Void)?
    /// Reported by every press that engages this display's region selection (issue #322), so the
    /// controller can hand this display the selection and clear any other display's. Exactly one
    /// selection exists at a time and it belongs to the display it was drawn on.
    var onSelectionClaimed: (() -> Void)?

    init(frozen: FrozenScreen, mode: OverlayMode) {
        self.frozen = frozen
        self.mode = mode
        super.init(frame: CGRect(origin: .zero, size: frozen.frame.size))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: State pushed in by the controller

    /// Window-pick mode: highlight `pick`'s intersection with this display, or clear the highlight.
    /// A window straddling two displays highlights on both — each view clips to its own bounds.
    func setWindowHighlight(_ pick: PickableWindow?) {
        guard mode == .window else { return }
        guard let pick else {
            update(highlight: nil, readout: .none)
            return
        }
        let local = CaptureGeometry
            .screenLocalRect(fromAppKitGlobal: pick.frame, screenFrame: frozen.frame)
            .intersection(bounds)
        guard !local.isNull, !local.isEmpty else {
            update(highlight: nil, readout: .none)
            return
        }
        update(highlight: local, readout: .window(windowCaption(for: pick)))
    }

    /// ⌥ went down or up. Pushed in by the controller's event monitor as well as arriving through
    /// this view's own `flagsChanged(with:)`: an accessory app's overlay is only first responder
    /// on one display, and the drag may be happening on another.
    func setOptionHeld(_ held: Bool) {
        guard optionHeld != held else { return }
        // Measured before the flag moves, for the same reason `update(highlight:readout:)` measures
        // before it moves `highlight`: releasing ⌥ drops the point measurement and *narrows* the
        // badge, so only the layout from before the change still answers for the wide pill that has
        // to be erased (issue #331).
        let oldChrome = chromeRects
        optionHeld = held
        guard case .size = readout, showsPointsOnOption else { return }
        redrawBadgeAndHighlight(oldChrome: oldChrome)
    }

    /// The ratio lock changed under us (the menu was used on some display's overlay).
    ///
    /// A ratio picked while this display is holding a pending selection **reshapes that selection
    /// straight away** rather than waiting for the next drag. That is the whole gesture the lock
    /// exists for once selection is two-phase (issue #322): draw the region roughly, pick 4:3, and
    /// watch the rectangle on screen snap to it. Reshaping only on the next drag is what made the
    /// lock read as a setting for some future capture instead of a control over this one.
    ///
    /// Clearing the lock deliberately does *not* reshape anything back: there is no rectangle to
    /// go back to — `Free` means "stop constraining", not "undo", and silently resizing a
    /// selection the user has been adjusting would be the more surprising of the two.
    ///
    /// The repaint is the whole view, not the usual measured band. The badge's width now depends
    /// on the lock (it prints the engaged ratio), so the pill that has to be erased is the one
    /// laid out *before* the store changed — and by the time this is called that layout is gone,
    /// on every display the change is broadcast to. This runs once when a menu closes, never
    /// during a drag, so a full redraw is the cheap way to be right rather than a hot path.
    func ratioLockDidChange() {
        if let selection = pendingSelection, let lock = AspectRatioLockStore.shared.lock {
            let reshaped = lock.applied(to: selection, within: bounds)
            update(highlight: reshaped, readout: selectionReadout(for: reshaped))
        }
        needsDisplay = true
    }

    // MARK: - The pending selection (issue #322)

    /// Whether this display is holding a region selection the user can still grab, resize and
    /// confirm — as opposed to a window-pick highlight, a marquee still being dragged, or nothing.
    ///
    /// The one place `highlight` and `phase` are read as a single fact. Everything that cares
    /// about phase two — drawing the grips, hit-testing a press, choosing a cursor, deciding what
    /// Return means — goes through this or through `pendingSelection` below.
    var hasPendingSelection: Bool {
        guard mode == .region, let highlight, !highlight.isEmpty else { return false }
        switch phase {
        case .idle, .drawing: return false
        case .adjusting, .resizing, .moving: return true
        }
    }

    private var pendingSelection: CGRect? { hasPendingSelection ? highlight : nil }

    /// Accepts the pending selection, if there is one, and hands it to the controller — the single
    /// commit path for a region capture. Return, the keypad's Enter, a double-click inside the
    /// rectangle, and the controller's cross-display key monitor (Return, ⌘C, ⌘S) all arrive here.
    ///
    /// `intent` defaults to `.editor`, which is what every one of those mouse/Return sites means;
    /// ⌘C and ⌘S are the only callers that pass `.copy`/`.save`, and they do it through this same
    /// path rather than finishing the capture themselves — see `SelectionOverlayController.installKeyMonitor()`.
    ///
    /// A no-op with nothing pending, which is what makes it safe for the controller to call blind
    /// on whichever display it believes owns the selection.
    func commitPendingSelection(intent: CaptureIntent = .editor) {
        guard let selection = pendingSelection else { return }
        onSelectionCommitted?(selection, intent)
    }

    /// Drops this display's pending selection because a press on another display has claimed one.
    ///
    /// Deliberately silent: this is not a cancel and nothing is reported to the controller. The
    /// capture is still very much live, it has simply moved to the display the user moved to.
    func clearPendingSelection() {
        guard mode == .region else { return }
        setPhase(.idle)
        update(highlight: nil, readout: .none)
    }

    /// The single choke point for the state machine, standing in the same relation to `phase` that
    /// `update(highlight:readout:)` does to `highlight`.
    ///
    /// It exists because a phase change is invisible to `draw(_:)` *except* through
    /// `hasPendingSelection` — and the transition that flips it, releasing the marquee into phase
    /// two, normally lands on the exact rectangle the last `mouseDragged` already painted. Nothing
    /// else would then ask for a repaint, and the grips would simply never appear.
    ///
    /// The chrome is measured *before* the assignment for the same reason `update` measures it
    /// before moving `highlight`: the commit hint exists only while a selection is pending, so a
    /// press that drops phase two back into a new marquee would otherwise leave the caption it was
    /// showing painted on the frozen frame with nothing left to say it was ever there.
    private func setPhase(_ new: Phase) {
        guard phase != new else { return }
        let wasPending = hasPendingSelection
        let oldChrome = chromeRects
        phase = new
        guard wasPending != hasPendingSelection else { return }
        redraw(oldHighlight: highlight, oldChrome: oldChrome)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // AppKit has already clipped the context to `dirtyRect`, so a drag that only grows the
        // marquee by a few points re-blits only that band rather than the whole 5K frozen frame.
        // The clipped output is pixel-identical to a full redraw. Without this, a 120 Hz drag
        // re-rasterizes ~15 MP per frame — see the same reasoning in `CanvasView.draw`.
        ctx.interpolationQuality = .high
        ctx.draw(frozen.image, in: bounds)

        ctx.setFillColor(Theme.CaptureOverlay.scrimCG(alpha: Theme.CaptureOverlay.scrimAlpha))
        guard let highlight, !highlight.isEmpty else {
            // Nothing selected: plain scrim, no chrome at all. The idle hint bar that briefly lived
            // here (issue #263) is gone — two-phase selection (issue #322) leaves the mouse button
            // up with the badge on screen for as long as the user likes, so the ratio lock has a
            // reachable home again and the bar has nothing left to explain.
            ctx.fill(bounds)
            return
        }

        // Scrim everything *except* the highlight, in one fill: an even-odd clip of
        // (whole bounds) XOR (highlight) leaves the highlight showing the untouched frozen frame,
        // so the selection previews exactly the pixels that will be delivered.
        ctx.saveGState()
        ctx.addRect(bounds)
        ctx.addRect(highlight)
        ctx.clip(using: .evenOdd)
        ctx.fill(bounds)
        ctx.restoreGState()

        strokeBorder(around: highlight, in: ctx)
        // Grips only in phase two: while the marquee is still being dragged they would be eight
        // marks chasing the pointer, and in window-pick mode there is nothing to resize at all.
        if hasPendingSelection { drawSelectionHandles(around: highlight, in: ctx) }
        switch readout {
        case .window(let text):
            drawCaption(text, near: highlight, in: ctx)
        case .size, .none:
            if let layout = badgeLayout() { drawBadge(layout, in: ctx) }
        }
        // Outside the switch on purpose: the hint belongs to the *phase*, not to the readout, and
        // `hintLayout()` is the one place that decides whether there is a phase-two selection to
        // caption. A degraded `.none` readout (see `badgeLayout()`) still gets it.
        if let hint = hintLayout() { drawHint(hint, in: ctx) }
    }

    /// One-device-pixel border. Aligned to the backing grid first, so it lands on a whole device
    /// pixel instead of being smeared across two by antialiasing.
    private func strokeBorder(around rect: CGRect, in ctx: CGContext) {
        let hairline = 1 / max(window?.backingScaleFactor ?? 2, 1)
        let aligned = backingAlignedRect(rect, options: [.alignAllEdgesNearest])
            .insetBy(dx: hairline / 2, dy: hairline / 2)
        guard aligned.width > 0, aligned.height > 0 else { return }
        ctx.setLineWidth(hairline)
        // Region mode's border is part of the adaptive chrome and shares its colour with the grips
        // — always one colour, never a mixed set. Window-pick keeps its vermilion.
        ctx.setStrokeColor(mode == .window ? Theme.CaptureOverlay.windowHighlightCG : chromeCG)
        ctx.stroke(aligned)
    }

    private var badgeFont: NSFont {
        // Monospaced digits so the live readout doesn't jitter horizontally as the numbers change.
        .monospacedDigitSystemFont(ofSize: Theme.TypeSize.hud, weight: .medium)
    }

    /// The ⌥-revealed point size, one step down in size as well as in contrast — it is a secondary
    /// value on the same line, not a second reading competing with the pixels.
    private var badgeSecondaryFont: NSFont {
        .monospacedDigitSystemFont(ofSize: Theme.TypeSize.zoom, weight: .medium)
    }

    /// Pill-backed caption, placed just below the highlight, or inside its top edge when there is
    /// no room below (a selection dragged down to the bottom of the screen).
    ///
    /// Window-pick mode only. The region drag's readout became the accent badge in issue #259; the
    /// window caption is a different thing — an app's name and the size it *would* deliver — and
    /// it stays a neutral pill under the window it is offering, where an accent badge would read
    /// as a second highlight competing with the vermilion border already around that window.
    private func drawCaption(_ caption: String, near rect: CGRect, in ctx: CGContext) {
        guard !caption.isEmpty else { return }

        let attributed = NSAttributedString(string: caption, attributes: [
            .font: badgeFont,
            .foregroundColor: Theme.CaptureOverlay.ink,
        ])
        let textSize = attributed.size()
        let pillSize = CGSize(
            width: textSize.width + Theme.Space.s * 2,
            height: textSize.height + Theme.Space.xs * 2
        )

        var origin = CGPoint(
            x: rect.midX - pillSize.width / 2,
            y: rect.minY - Theme.Space.s - pillSize.height
        )
        if origin.y < bounds.minY + Theme.Space.xs {
            origin.y = rect.minY + Theme.Space.s
        }
        origin.x = min(max(origin.x, bounds.minX + Theme.Space.xs), bounds.maxX - pillSize.width - Theme.Space.xs)

        let pill = CGRect(origin: origin, size: pillSize)
        ctx.setFillColor(Theme.CaptureOverlay.scrimCG(alpha: Theme.CaptureOverlay.readoutScrimAlpha))
        ctx.addPath(CGPath(roundedRect: pill, cornerWidth: Theme.Radius.field, cornerHeight: Theme.Radius.field, transform: nil))
        ctx.fillPath()

        attributed.draw(at: CGPoint(x: pill.minX + Theme.Space.s, y: pill.minY + Theme.Space.xs))
    }

    /// Size the delivered image will have, in **device pixels** — read straight off the same
    /// `CaptureGeometry.cropRect` the capture uses, so the readout can never disagree with the PNG.
    ///
    /// The point size travels with it for the ⌥ reveal, and is derived from the *crop* rather than
    /// from the dragged rect for the same reason: the crop is the selection after outward rounding
    /// and clamping, so the two numbers in the badge can never contradict each other either.
    private func selectionReadout(for rect: CGRect) -> Readout {
        guard let crop = CaptureGeometry.cropRect(forSelectionInScreenPoints: rect, on: frozen) else { return .none }
        let scale = frozen.scale > 0 ? frozen.scale : 1
        return .size(
            pixels: crop.size,
            points: CGSize(width: crop.width / scale, height: crop.height / scale)
        )
    }

    // MARK: - Size badge (issues #259, #263)

    /// What the badge shows when no ratio is engaged, and — since the owner could not tell from
    /// the menu whether anything was locked at all — the title of the menu's own first row. One
    /// constant so the two can never drift into calling the same state two different words.
    private static let freeRatioLabel = "Free"

    /// One laid-out badge: the pill, the text runs inside it, and the lock control's circle.
    ///
    /// A value rather than state stashed while drawing, because `draw(_:)` is clipped to the dirty
    /// rect — a hit area recorded there would go stale the moment a repaint skipped the badge, and
    /// the lock would stop responding to clicks in exactly the situations that are hardest to
    /// reproduce. `draw(_:)` and `mouseDown(with:)` each ask for a fresh layout instead.
    private struct BadgeLayout {
        let pill: CGRect
        let runs: [(text: NSAttributedString, origin: CGPoint)]
        let lockControl: CGRect
        let isLocked: Bool
    }

    /// Whether ⌥ has anything to reveal on this display. On a 1× panel the point size and the
    /// pixel size print the same two numbers, and a modifier that visibly does nothing reads as a
    /// bug — so the reveal is offered only where the two actually differ.
    private var showsPointsOnOption: Bool { abs(frozen.scale - 1) > 0.001 }

    /// A pixel or point measurement as it appears in the badge. Goes through
    /// `CaptureGeometry.pixelLength` rather than `Int(_:)` for the reason spelled out there: the
    /// integer conversion *traps* on a non-finite double, and a dash in the badge is a far better
    /// outcome than a crash while the user is mid-drag.
    private func number(_ value: CGFloat) -> String {
        CaptureGeometry.pixelLength(value).map(String.init) ?? "–"
    }

    private func run(_ string: String, font: NSFont, alpha: CGFloat) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [
            .font: font,
            .foregroundColor: Theme.CaptureOverlay.ink.withAlphaComponent(alpha),
        ])
    }

    /// Where the size badge sits right now, or `nil` when there is nothing to anchor it to — which
    /// is window-pick mode (no badge there at all) and region mode before a drag has produced a
    /// rectangle. There is no idle badge: with nothing selected the overlay draws bare scrim.
    ///
    /// It is no longer only a *mid-drag* badge. Two-phase selection (issue #322) leaves it on
    /// screen with the button up for as long as the user is adjusting the rectangle, which is what
    /// finally makes the lock control inside it clickable — the whole reason issue #263 had to
    /// invent an idle hint bar, and the reason that bar is gone again.
    private func badgeLayout() -> BadgeLayout? {
        guard mode == .region, let highlight, !highlight.isEmpty else { return nil }

        let lock = AspectRatioLockStore.shared.lock
        let diameter = Theme.Size.captureLockControl
        let gap = Theme.Space.xs

        let leading: NSAttributedString?
        let trailing: NSAttributedString

        switch readout {
        case .size(let pixels, let points):
            // The lock takes the slot the `×` used to occupy, so engaging a ratio does not make
            // the badge grow — the two states share one slot (issue #263).
            leading = run(number(pixels.width), font: badgeFont, alpha: 1)
            let tail = NSMutableAttributedString()
            tail.append(run(number(pixels.height), font: badgeFont, alpha: 1))
            tail.append(run(" px", font: badgeFont, alpha: Theme.CaptureOverlay.badgeUnitAlpha))
            if let lock {
                // The engaged ratio, in the badge itself: the padlock alone says "locked" but not
                // *to what*, and opening the menu to find out is the round trip the badge exists
                // to save. Nothing is added when nothing is engaged — an open padlock already
                // reads as free, and widening the pill in the common case to say so would be a
                // cost paid by every drag for a state the user is not in.
                tail.append(run(" · \(lock.badgeLabel)", font: badgeFont, alpha: Theme.CaptureOverlay.badgeUnitAlpha))
            }
            if optionHeld, showsPointsOnOption {
                // One line with a separator, not a second row: this lays out a single strip, and
                // `1550 × 1176 px · 775 × 588 pt` reads better in a narrow pill than a block that
                // doubles the badge's height in the middle of a drag.
                tail.append(run(
                    " · \(number(points.width)) × \(number(points.height)) pt",
                    font: badgeSecondaryFont,
                    alpha: Theme.CaptureOverlay.badgeSecondaryAlpha
                ))
            }
            trailing = tail
        case .window, .none:
            // `.window` can never actually reach this arm — `setWindowHighlight` only produces
            // that readout in `mode == .window`, which the guard above has already excluded.
            // `.none` is real: `selectionReadout(for:)` returns it when
            // `CaptureGeometry.cropRect(forSelectionInScreenPoints:on:)` can't derive a crop for
            // the rect being dragged right now. That happens when `FrozenScreen.scale` — derived
            // from *width* alone (`imagePixelSize.width / frame.width`) and then applied to height
            // too — disagrees with the frozen image's actual height, which is the documented way
            // the mandatory `screencapture -D` fallback (`ScreenCapture.captureDisplay(_:)`) can
            // behave if the display list shifts between the freeze and the drag. So this arm is
            // the degraded mid-drag reading for that failure, not an idle one: it still anchors to
            // `highlight` below like the `.size` case, just with no pixel size to print.
            leading = nil
            trailing = run(
                lock?.badgeLabel ?? Self.freeRatioLabel,
                font: badgeFont,
                alpha: Theme.CaptureOverlay.badgeUnitAlpha
            )
        }

        let leadingWidth = leading?.size().width ?? 0
        let textHeight = max(leading?.size().height ?? 0, trailing.size().height)
        let pillSize = CGSize(
            width: (leading == nil ? 0 : leadingWidth + gap)
                + diameter + gap + trailing.size().width + Theme.Space.s * 2,
            height: max(textHeight, diameter) + Theme.Space.xs * 2
        )

        // Above the selection's top-left corner: it never covers what is directly under the
        // selection, and it does not slide sideways as the rectangle grows. Unconditional now —
        // the guard above already guarantees a non-empty `highlight` to anchor to.
        var origin = CGPoint(x: highlight.minX, y: highlight.maxY + Theme.Space.s)
        if origin.y + pillSize.height > bounds.maxY - Theme.Space.xs {
            // Dragged to the very top of the display — tuck it inside the selection's top edge.
            origin.y = highlight.maxY - Theme.Space.s - pillSize.height
        }
        origin.x = clamp(origin.x, lower: bounds.minX + Theme.Space.xs, upper: bounds.maxX - pillSize.width - Theme.Space.xs)
        origin.y = clamp(origin.y, lower: bounds.minY + Theme.Space.xs, upper: bounds.maxY - pillSize.height - Theme.Space.xs)

        let pill = CGRect(origin: origin, size: pillSize)
        let textY = pill.midY - textHeight / 2
        var runs: [(text: NSAttributedString, origin: CGPoint)] = []
        var x = pill.minX + Theme.Space.s
        if let leading {
            runs.append((leading, CGPoint(x: x, y: textY)))
            x += leadingWidth + gap
        }
        let lockControl = CGRect(x: x, y: pill.midY - diameter / 2, width: diameter, height: diameter)
        x += diameter + gap
        runs.append((trailing, CGPoint(x: x, y: textY)))

        return BadgeLayout(pill: pill, runs: runs, lockControl: lockControl, isLocked: lock != nil)
    }

    private func drawBadge(_ layout: BadgeLayout, in ctx: CGContext) {
        ctx.setFillColor(Theme.CaptureOverlay.badgeCG)
        ctx.addPath(CGPath(
            roundedRect: layout.pill,
            cornerWidth: Theme.Radius.field,
            cornerHeight: Theme.Radius.field,
            transform: nil
        ))
        ctx.fillPath()

        ctx.setFillColor(Theme.CaptureOverlay.inkCG(alpha: layout.isLocked
            ? Theme.CaptureOverlay.lockControlEngagedAlpha
            : Theme.CaptureOverlay.lockControlAlpha))
        ctx.fillEllipse(in: layout.lockControl)
        drawLockGlyph(in: layout.lockControl, closed: layout.isLocked, in: ctx)

        for item in layout.runs { item.text.draw(at: item.origin) }
    }

    // MARK: - Commit hint (issue #322)

    /// What the caption under a pending selection says. Return (or a double-click) opens the
    /// editor, ⌘C and ⌘S finish the capture on the spot with no editor at all (issue #324), and Esc
    /// is the way out; none of that is guessable from a rectangle sitting still on a frozen
    /// screenshot, and the author knowing it is not the test. The double-click is left unmentioned
    /// on purpose — the line is already at its limit and Return already covers "how do I accept
    /// this with the editor."
    private static let commitHint = "⏎ capture · ⌘C copy · ⌘S save · ⎋ cancel"

    /// One laid-out hint caption. A value computed fresh per `draw(_:)` for exactly the reason
    /// `BadgeLayout` is — see that type.
    private struct HintLayout {
        let pill: CGRect
        let text: NSAttributedString
        let textOrigin: CGPoint
    }

    /// Where the commit hint sits right now, or `nil` when there is nothing to explain.
    ///
    /// Gated on `hasPendingSelection`, which is what keeps it off the screen during the initial
    /// marquee: mid-drag the user is not deciding whether to commit, and a caption chasing the
    /// pointer would be one more thing moving. It *does* stay up while a grip or the rectangle is
    /// being dragged in phase two, where the two keys it names are still exactly what comes next.
    ///
    /// Below the selection, mirroring the badge above it — the two never collide, and a caption
    /// under the rectangle is where the eye already is once the rectangle is framed. Same tuck as
    /// the badge's when there is no room outside: inside the near edge rather than off the display.
    private func hintLayout() -> HintLayout? {
        guard hasPendingSelection, let highlight else { return nil }

        let text = run(
            Self.commitHint,
            font: badgeSecondaryFont,
            alpha: Theme.CaptureOverlay.badgeSecondaryAlpha
        )
        let textSize = text.size()
        let pillSize = CGSize(
            width: textSize.width + Theme.Space.s * 2,
            height: textSize.height + Theme.Space.xs * 2
        )

        var origin = CGPoint(
            x: highlight.midX - pillSize.width / 2,
            y: highlight.minY - Theme.Space.s - pillSize.height
        )
        if origin.y < bounds.minY + Theme.Space.xs {
            // Dragged to the very bottom of the display — tuck it inside the selection's bottom edge.
            origin.y = highlight.minY + Theme.Space.s
        }
        origin.x = clamp(origin.x, lower: bounds.minX + Theme.Space.xs, upper: bounds.maxX - pillSize.width - Theme.Space.xs)
        origin.y = clamp(origin.y, lower: bounds.minY + Theme.Space.xs, upper: bounds.maxY - pillSize.height - Theme.Space.xs)

        let pill = CGRect(origin: origin, size: pillSize)
        return HintLayout(
            pill: pill,
            text: text,
            textOrigin: CGPoint(x: pill.minX + Theme.Space.s, y: pill.midY - textSize.height / 2)
        )
    }

    /// The badge's pill, quieter: same fill and radius so the two read as one family, but the
    /// smaller font at `badgeSecondaryAlpha` — this is instruction, not measurement, and it must
    /// not compete with the numbers above the rectangle.
    ///
    /// Not a control. `mouseDown(with:)` never asks for this layout, so a press here does whatever
    /// the pixels under it would have done anyway (usually a `.bottom` grip, which is the right
    /// answer — the hint sits in that grip's outward tolerance).
    private func drawHint(_ layout: HintLayout, in ctx: CGContext) {
        ctx.setFillColor(Theme.CaptureOverlay.badgeCG)
        ctx.addPath(CGPath(
            roundedRect: layout.pill,
            cornerWidth: Theme.Radius.field,
            cornerHeight: Theme.Radius.field,
            transform: nil
        ))
        ctx.fillPath()
        layout.text.draw(at: layout.textOrigin)
    }

    // MARK: - Selection chrome (issue #322)
    //
    // Everything about how a pending region selection *looks* lives in this section: which colour
    // it is drawn in, how that colour is chosen, and the geometry of all eight grips. The exact
    // treatment is still being settled, so a swap has to stay one edit rather than a hunt through
    // `draw(_:)`. The only thing outside it that depends on any of this is `strokeBorder`, which
    // reads `chromeCG` so the border and the grips can never disagree, and `invalidationRect(for:)`,
    // which grows by `handleOutset`.

    /// Long edge, in samples, of the downscaled luminance copy of this display's frozen frame.
    ///
    /// 64 is the point where the grid stops being about pixels and starts being about *regions*:
    /// each cell already averages a few thousand real pixels on a 5K panel, which is exactly the
    /// question being asked ("is what is behind this rectangle broadly light or broadly dark?"),
    /// and the whole buffer is a few kilobytes.
    private static let luminanceGridLongEdge = 64

    /// A downscaled 8-bit grayscale copy of `frozen.image`, in the bitmap's own row order —
    /// row 0 is the **bottom** of the display, matching this unflipped view.
    private struct LuminanceGrid {
        let width: Int
        let height: Int
        /// Read back from the context rather than assumed: CoreGraphics is free to pad a row.
        let bytesPerRow: Int
        let samples: [UInt8]
    }

    /// Built once, lazily, on the first press that produces a rectangle — one allocation per
    /// display per capture. `didBuildLuminanceGrid` distinguishes "not built yet" from "built and
    /// failed", so a display CoreGraphics refused to downscale is not retried on every drag event.
    private var luminanceGrid: LuminanceGrid?
    private var didBuildLuminanceGrid = false

    /// Which of the two chrome colours is in force. Carried as state across draws **on purpose**:
    /// it is the memory half of the hysteresis in `updateChromeTone()`.
    private var chromeIsOnLightBackdrop = false

    /// Mean luminance at or above which the chrome switches to the light-backdrop colour…
    private static let chromeLightThreshold: CGFloat = 0.55
    /// …and at or below which it switches back. The gap between the two is the whole point — see
    /// `updateChromeTone()`. **Do not collapse these into one number.**
    private static let chromeDarkThreshold: CGFloat = 0.45

    /// The one colour the selection's border and all eight grips are drawn in.
    private var chromeCG: CGColor {
        chromeIsOnLightBackdrop
            ? Theme.CaptureOverlay.chromeOnLightCG
            : Theme.CaptureOverlay.chromeOnDarkCG
    }

    /// Re-decides the chrome colour for whatever the selection now covers.
    ///
    /// Called from `update(highlight:readout:)` and nowhere else, so the decision is made once per
    /// state change rather than once per `draw(_:)` — `draw` runs on every dirty band of every
    /// drag event and must never be the thing that samples an image.
    ///
    /// **Two thresholds, not one.** A single cut-off would flip the colour back and forth several
    /// times a second while the user drags a rectangle across the boundary between a light and a
    /// dark region — the mean wanders across that one number as cells enter and leave the
    /// selection. So the colour changes to light-backdrop only above `chromeLightThreshold` and
    /// back only below `chromeDarkThreshold`, and inside the gap it keeps whatever it already was.
    /// That is hysteresis, and collapsing it back to one comparison reintroduces the flicker.
    ///
    /// With nothing selected, or with no grid to read, the answer is the dark-backdrop colour —
    /// white, the colour the marquee has always been.
    private func updateChromeTone() {
        guard mode == .region,
              let highlight, !highlight.isEmpty,
              let mean = meanLuminance(under: highlight)
        else {
            chromeIsOnLightBackdrop = false
            return
        }
        if mean >= Self.chromeLightThreshold {
            chromeIsOnLightBackdrop = true
        } else if mean <= Self.chromeDarkThreshold {
            chromeIsOnLightBackdrop = false
        }
    }

    /// Average luminance of the grid cells `rect` (view points) covers, in `0...1`, or `nil` when
    /// there is nothing to average.
    ///
    /// A handful of bytes summed per call: even a full-screen selection is at most 64 × 64 cells,
    /// which is why this can afford to run on every state change while building the grid cannot.
    private func meanLuminance(under rect: CGRect) -> CGFloat? {
        guard bounds.width > 0, bounds.height > 0, let grid = luminanceGridIfNeeded() else { return nil }
        let rect = rect.standardized.intersection(bounds)
        guard !rect.isNull, !rect.isEmpty else { return nil }

        let scaleX = CGFloat(grid.width) / bounds.width
        let scaleY = CGFloat(grid.height) / bounds.height
        // Outward on both ends, so a rectangle thinner than one cell still reads the cell it is
        // standing on rather than an empty range.
        let firstColumn = clampIndex(((rect.minX - bounds.minX) * scaleX).rounded(.down), upper: grid.width - 1)
        let lastColumn = max(firstColumn, clampIndex(((rect.maxX - bounds.minX) * scaleX).rounded(.up) - 1, upper: grid.width - 1))
        let firstRow = clampIndex(((rect.minY - bounds.minY) * scaleY).rounded(.down), upper: grid.height - 1)
        let lastRow = max(firstRow, clampIndex(((rect.maxY - bounds.minY) * scaleY).rounded(.up) - 1, upper: grid.height - 1))

        var total = 0
        var count = 0
        for row in firstRow...lastRow {
            let base = row * grid.bytesPerRow
            for column in firstColumn...lastColumn {
                total += Int(grid.samples[base + column])
                count += 1
            }
        }
        guard count > 0 else { return nil }
        return CGFloat(total) / CGFloat(count) / 255
    }

    /// A finite `CGFloat` as a grid index inside `0...upper`. Separate from the arithmetic above
    /// because `Int(_:)` *traps* on a non-finite double, and a selection rect is arrived at through
    /// enough arithmetic that a defensive conversion is cheaper than reasoning about all of it.
    private func clampIndex(_ value: CGFloat, upper: Int) -> Int {
        guard value.isFinite else { return 0 }
        return min(max(Int(value.rounded(.towardZero)), 0), max(0, upper))
    }

    private func luminanceGridIfNeeded() -> LuminanceGrid? {
        if didBuildLuminanceGrid { return luminanceGrid }
        didBuildLuminanceGrid = true
        luminanceGrid = makeLuminanceGrid()
        return luminanceGrid
    }

    /// Downscales the frozen frame into a single-channel grayscale bitmap.
    ///
    /// Drawing the whole `CGImage` into a 64-px context once is the cheap way to do this: the
    /// resampling happens inside CoreGraphics on the GPU-backed path, and the alternative — reading
    /// the full-resolution pixels and averaging them here — is tens of megabytes moved through the
    /// CPU on a 5K display, mid-drag.
    private func makeLuminanceGrid() -> LuminanceGrid? {
        let image = frozen.image
        let longEdge = max(image.width, image.height)
        guard longEdge > 0 else { return nil }

        let scale = min(1, CGFloat(Self.luminanceGridLongEdge) / CGFloat(longEdge))
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = ctx.data else { return nil }

        let bytesPerRow = ctx.bytesPerRow
        let samples = [UInt8](UnsafeRawBufferPointer(start: data, count: bytesPerRow * height))
        return LuminanceGrid(width: width, height: height, bytesPerRow: bytesPerRow, samples: samples)
    }

    /// How far the grip furniture reaches outside the selection, in points.
    ///
    /// Derived from the same tokens the marks are drawn from rather than typed as a number next to
    /// them, because `invalidationRect(for:)` grows by exactly this: a treatment that reaches
    /// further than the invalidation believes leaves stale furniture painted on the frozen frame,
    /// and that is the one failure mode of this whole affordance that nothing else would catch.
    private static var handleOutset: CGFloat {
        max(Theme.Size.captureHandleThickness, Theme.Size.captureHandleDot) / 2
    }

    /// Draws the eight grips on a selection that is waiting to be confirmed: an L-bracket at each
    /// corner, a dot at each edge midpoint, all in `chromeCG`.
    ///
    /// Flat fill, no outline, no shadow. The legibility comes from having *picked* a colour that
    /// contrasts with what is behind the rectangle (`updateChromeTone()`), not from a rim trying to
    /// make one colour survive every backdrop — at three points across, a rim reads as a smudge,
    /// and by the time white furniture needs one it has already disappeared into the document
    /// underneath it.
    ///
    /// It knows nothing about hit-testing, which is `SelectionAdjustment.handle(at:of:)`'s job and
    /// deliberately more generous than anything drawn here — every macOS resize grip is bigger
    /// than it looks, and tying the target to the mark would shrink the target every time the mark
    /// got quieter.
    private func drawSelectionHandles(around rect: CGRect, in ctx: CGContext) {
        let thickness = Theme.Size.captureHandleThickness
        let dot = Theme.Size.captureHandleDot
        // The bracket is clamped on a small selection so the four corners cannot overlap into a
        // solid frame — at that size the marks would read as a thick border rather than as grips.
        let arm = min(Theme.Size.captureHandleArm, min(rect.width, rect.height) * 0.4)
        guard arm > thickness else { return }

        let path = CGMutablePath()
        for handle in SelectionHandle.corners {
            path.addPath(cornerBracket(handle, on: rect, arm: arm, thickness: thickness))
        }
        // Edge dots are dropped on an edge too short to host one clear of the two corner brackets,
        // for the same reason the arm is clamped — and it mirrors the hit-testing, where an edge
        // whose whole length is inside the corners' tolerance stops being grabbable at all.
        for handle in SelectionHandle.edges {
            let span = handle.vertical == nil ? rect.height : rect.width
            guard span >= arm * 2 + dot else { continue }
            let centre = handle.center(in: rect)
            path.addEllipse(in: CGRect(
                x: centre.x - dot / 2,
                y: centre.y - dot / 2,
                width: dot,
                height: dot
            ))
        }

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(chromeCG)
        ctx.fillPath()
        ctx.restoreGState()
    }

    /// One corner's L, as a single six-point outline rather than two overlapping bars — one path
    /// keeps the fill rule and any future stroke honest at the joint.
    ///
    /// The bracket **straddles** the selection border — half its thickness outside, half in. That
    /// is what makes it read as gripping the rectangle rather than as decoration sitting inside
    /// it, and it is why the furniture reaches outside the rect at all (see `handleOutset`).
    private func cornerBracket(
        _ handle: SelectionHandle,
        on rect: CGRect,
        arm: CGFloat,
        thickness: CGFloat
    ) -> CGPath {
        let centre = handle.center(in: rect)
        // Which way the arms run from the corner: towards the middle of the rectangle on both
        // axes. `.low` is `minX`/`minY`, so its arms run positive.
        let towardsX: CGFloat = handle.horizontal == .low ? 1 : -1
        let towardsY: CGFloat = handle.vertical == .low ? 1 : -1

        let outerX = centre.x - towardsX * thickness / 2
        let innerX = centre.x + towardsX * thickness / 2
        let outerY = centre.y - towardsY * thickness / 2
        let innerY = centre.y + towardsY * thickness / 2
        let endX = outerX + towardsX * arm
        let endY = outerY + towardsY * arm

        let path = CGMutablePath()
        path.move(to: CGPoint(x: endX, y: outerY))
        path.addLine(to: CGPoint(x: outerX, y: outerY))
        path.addLine(to: CGPoint(x: outerX, y: endY))
        path.addLine(to: CGPoint(x: innerX, y: endY))
        path.addLine(to: CGPoint(x: innerX, y: innerY))
        path.addLine(to: CGPoint(x: endX, y: innerY))
        path.closeSubpath()
        return path
    }

    /// The padlock inside the lock control, traced by hand in a 10 × 11 unit box scaled into
    /// `control`.
    ///
    /// A path rather than an SF Symbol: this draws straight into a `CGContext` over a frozen
    /// screenshot, where a template `NSImage` would have to be tinted and cached first, and the
    /// glyph is nine points across. Locked closes the shackle over the body; unlocked swings it
    /// clear to the right. At this size the shackle is the hint and the hit-area's brightness
    /// carries the rest of the signal, which is why both change together.
    private func drawLockGlyph(in control: CGRect, closed: Bool, in ctx: CGContext) {
        let unit = min(control.width, control.height) / 15
        guard unit > 0 else { return }
        let box = CGRect(
            x: control.midX - 5 * unit,
            y: control.midY - 5.5 * unit,
            width: 10 * unit,
            height: 11 * unit
        )
        // The trace is written top-left-origin, like the approved mockup's SVG; this view is not
        // flipped, so y is mirrored on the way in.
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: box.minX + x * unit, y: box.maxY - y * unit)
        }

        let body = CGRect(
            x: box.minX + unit,
            y: box.maxY - 10.2 * unit,
            width: 8 * unit,
            height: 5.6 * unit
        )
        ctx.setFillColor(Theme.CaptureOverlay.inkCG)
        ctx.addPath(CGPath(roundedRect: body, cornerWidth: 1.2 * unit, cornerHeight: 1.2 * unit, transform: nil))
        ctx.fillPath()

        let centerX: CGFloat = closed ? 5 : 6.4
        let shackle = CGMutablePath()
        // 0 → π counter-clockwise in this y-up space sweeps the top half: the arch of the shackle.
        shackle.addArc(center: point(centerX, 3.3), radius: 2.5 * unit, startAngle: 0, endAngle: .pi, clockwise: false)
        if closed {
            shackle.move(to: point(centerX - 2.5, 3.3))
            shackle.addLine(to: point(centerX - 2.5, 4.9))
        }
        shackle.move(to: point(centerX + 2.5, 3.3))
        shackle.addLine(to: point(centerX + 2.5, 4.9))

        ctx.setStrokeColor(Theme.CaptureOverlay.inkCG)
        ctx.setLineWidth(1.15 * unit)
        ctx.setLineCap(.round)
        ctx.addPath(shackle)
        ctx.strokePath()
    }

    // MARK: - Aspect-ratio menu (issue #263)

    /// Opens the ratio menu on the lock control. Order and grouping are issue #263's, with one
    /// row added in front: `Free`, a separator, `1:1`, a separator, the landscape group, a
    /// separator, its portrait inverses, a separator, `Current Ratio` — with the checkmark in the
    /// icon column macOS menus already use.
    ///
    /// `Free` is stated rather than implied. Un-checking the active row was the only way back to
    /// an unconstrained selection, which is a gesture a menu of ratios gives nobody a reason to
    /// try; and with the checkmark on `Free` the menu now answers "am I locked at all?" the same
    /// way it answers "to what?".
    private func presentRatioMenu(at point: CGPoint) {
        let menu = NSMenu()
        // Nothing here routes through the responder chain, so `Current Ratio`'s enablement has to
        // be stated rather than validated (the same reason `EditorCommandAvailability` exists).
        menu.autoenablesItems = false
        menu.addItem(freeRatioItem())
        menu.addItem(.separator())
        menu.addItem(ratioItem(.square))
        menu.addItem(.separator())
        for preset in AspectRatioLock.landscapePresets { menu.addItem(ratioItem(preset)) }
        menu.addItem(.separator())
        for preset in AspectRatioLock.portraitPresets { menu.addItem(ratioItem(preset)) }
        menu.addItem(.separator())
        menu.addItem(currentRatioItem())

        // A menu opens at the pop-up-menu window level, which is far *below* `.screenSaver` — the
        // level this overlay must use so the Dock cannot slide out over a selection. Left alone,
        // the menu would be drawn behind the frozen frame and be invisible. Dropping this one
        // window just under the menu level for the duration keeps it above the Dock and the menu
        // bar while letting the menu through, and `popUp` is synchronous, so the level is restored
        // before the user can do anything else.
        let restoreLevel = window?.level
        window?.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)) - 1)
        _ = menu.popUp(positioning: nil, at: point, in: self)
        if let restoreLevel { window?.level = restoreLevel }

        onRatioLockChanged?()
    }

    /// `Free` — no lock at all. It carries its own action rather than joining `chooseRatio(_:)`:
    /// that one keys off `representedObject as? AspectRatioLock`, and "no ratio" has no value to
    /// put there, so it would fall straight through the guard and do nothing.
    private func freeRatioItem() -> NSMenuItem {
        let item = NSMenuItem(title: Self.freeRatioLabel, action: #selector(chooseFreeRatio), keyEquivalent: "")
        item.target = self
        item.state = AspectRatioLockStore.shared.lock == nil ? .on : .off
        return item
    }

    @objc private func chooseFreeRatio() {
        AspectRatioLockStore.shared.set(nil)
    }

    private func ratioItem(_ preset: AspectRatioLock) -> NSMenuItem {
        let item = NSMenuItem(title: preset.title, action: #selector(chooseRatio(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = preset
        item.state = AspectRatioLockStore.shared.lock == preset ? .on : .off
        return item
    }

    /// `Current Ratio` freezes a ratio the user already has in hand — and **names it**, because
    /// "current" on its own asks the user to remember a proportion they never measured. The row
    /// reads `Current Ratio (1.60:1)`, the same string the badge prints for a frozen ratio
    /// (`AspectRatioLock.numericLabel`).
    ///
    /// The rectangle on screen is read first. Two-phase selection (issue #322) means there now
    /// *is* a live selection whenever this menu can be opened — the whole reason it can be opened
    /// is that the mouse button is up with a rectangle waiting — so the ratio the user most
    /// obviously means by "current" is the one they are looking at. The region captured most
    /// recently this session (`LastRegionStore`, the same session-scoped store behind "Capture
    /// Same Region Again") is the fallback, which is what this row read before and still covers
    /// the case of a menu opened on a display holding nothing.
    ///
    /// With neither, there is nothing to freeze and the row is disabled rather than removed: a row
    /// that comes and goes is worse than one that greys out.
    private func currentRatioItem() -> NSMenuItem {
        let frozenRatio = pendingSelection.flatMap { AspectRatioLock.frozen(from: $0) }
            ?? LastRegionStore.shared.region.flatMap { AspectRatioLock.frozen(from: $0.selectionInScreenPoints) }
        let title = frozenRatio.map { "Current Ratio (\($0.numericLabel))" } ?? "Current Ratio"
        let item = NSMenuItem(title: title, action: #selector(chooseRatio(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = frozenRatio
        item.isEnabled = frozenRatio != nil
        if case .custom = AspectRatioLockStore.shared.lock { item.state = .on }
        return item
    }

    @objc private func chooseRatio(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? AspectRatioLock else { return }
        AspectRatioLockStore.shared.toggle(choice)
    }

    /// Approximate delivered size: the window's point size at *this* display's scale. The real
    /// capture is sized from `SCContentFilter.pointPixelScale`, which agrees whenever the window
    /// lies on one display — the only case where the two differ is a window straddling displays of
    /// different scales, and then the two overlays honestly disagree about what the crop would be.
    ///
    /// The size goes through `CaptureGeometry.pixelLength` rather than straight into `Int(_:)`,
    /// which traps rather than misbehaves on a non-finite double: `pick.frame` originates in another
    /// process's window state via ScreenCaptureKit. `pickableWindows` already rejects a non-finite
    /// frame at the boundary, so reaching the `nil` branch here means something upstream changed —
    /// and a caption with no size in it is a fine outcome, where crashing while the user is hovering
    /// windows is not.
    private func windowCaption(for pick: PickableWindow) -> String {
        let scale = frozen.scale
        guard let w = CaptureGeometry.pixelLength(pick.frame.width * scale),
              let h = CaptureGeometry.pixelLength(pick.frame.height * scale)
        else {
            return pick.appName
        }
        return "\(pick.appName) — \(w) × \(h) px"
    }

    // MARK: - Invalidation

    private func update(highlight new: CGRect?, readout newReadout: Readout) {
        guard highlight != new || readout != newReadout else { return }
        let oldHighlight = highlight
        // Measured from the state that is about to be replaced — see `redraw`. At this point
        // `highlight` is still the old value, so the layouts still answer for the pills that are
        // about to move rather than the ones that have just been laid out.
        let oldChrome = chromeRects
        highlight = new
        readout = newReadout
        // The chrome colour is a function of what the rectangle now covers, so it is re-decided
        // here rather than in `draw(_:)`: this runs once per state change, `draw(_:)` runs once per
        // dirty band per drag event and must never be the thing that samples an image. The
        // invalidation below already covers both the old and the new rectangle, which is exactly
        // the area a recoloured border and its grips need.
        updateChromeTone()
        redraw(oldHighlight: oldHighlight, oldChrome: oldChrome)
    }

    /// Every pill anchored to the selection but laid out *outside* `invalidationRect(for:)`'s pad:
    /// the size badge above the rectangle and the commit hint below it.
    ///
    /// Read as one list rather than two optionals because the two are the same problem — both are
    /// measured, both can be several times wider than a narrow selection, and both have to be
    /// unioned into the dirty rect from *before* a change as well as after it. A third such pill
    /// joins this array and needs no other edit.
    private var chromeRects: [CGRect] {
        [badgeLayout()?.pill, hintLayout()?.pill].compactMap { $0 }
    }

    /// Repaints for a change that leaves the highlight where it is — a modifier going down or up,
    /// the ratio lock changing under the badge, or the grips appearing when a marquee lands in
    /// phase two on the exact rectangle the last drag already painted.
    ///
    /// `oldChrome` is a parameter rather than a fresh read here because these changes *do* resize a
    /// pill: releasing ⌥ narrows the badge, and chrome measured after the flag has moved describes
    /// only the new, narrower pill. Both ends of the union were then the same narrow rect, the wide
    /// pill's tail was never invalidated, and the point size stayed painted on the frozen frame
    /// wherever the selection was too narrow for `invalidationRect(for:)`'s pad to cover it
    /// (issue #331). Callers measure before they mutate, exactly as `update(highlight:readout:)` and
    /// `setPhase(_:)` do — no default is offered, because a caller that has not thought about its
    /// "before" is the bug.
    ///
    /// The one change that resizes a pill and has no "before" left to measure — the ratio lock,
    /// whose label the badge prints, applied after the shared store has already moved — repaints the
    /// whole view instead (see `ratioLockDidChange()`).
    private func redrawBadgeAndHighlight(oldChrome: [CGRect]) {
        redraw(oldHighlight: highlight, oldChrome: oldChrome)
    }

    /// Invalidates everything the marquee, its grips, the badge and the commit hint occupy now,
    /// plus everything they occupied a moment ago.
    ///
    /// The two pills are unioned in **measured**, not approximated by padding the highlight: the
    /// badge is anchored to the selection's top-left corner and the hint is centred under its
    /// bottom edge, either can be several times wider than a narrow selection, and the badge grows
    /// sideways again when ⌥ reveals the point size. A fixed pad that happened to be too small
    /// would leave the previous pill smeared on the frozen frame — which is precisely what a
    /// rectangle dragged upwards over where its own hint used to be would show.
    private func redraw(oldHighlight: CGRect?, oldChrome: [CGRect]) {
        var dirty = CGRect.null
        for rect in [oldHighlight, highlight] {
            if let rect { dirty = dirty.union(invalidationRect(for: rect)) }
        }
        for pill in oldChrome + chromeRects {
            dirty = dirty.union(pill.insetBy(dx: -Theme.Space.xs, dy: -Theme.Space.xs))
        }
        let clipped = dirty.intersection(bounds)
        if clipped.isNull || clipped.isEmpty {
            needsDisplay = true
            return
        }
        setNeedsDisplay(clipped)
    }

    /// Region that must be repainted for `rect`'s border and grips to appear or disappear cleanly,
    /// with room for the window-pick pill under it. The size badge and the commit hint are
    /// measured instead, and handled separately in `redraw` — see `chromeRects`.
    ///
    /// The grip furniture straddles the border and therefore reaches *outside* the rectangle, so
    /// the pad is the larger of the two demands rather than the caption's alone. Today the caption
    /// wins by a wide margin and this looks like dead arithmetic; it is the thing that keeps a
    /// future, larger handle treatment from silently leaving stale marks on the frozen frame,
    /// which is a bug nobody would think to look for here.
    private func invalidationRect(for rect: CGRect) -> CGRect {
        let caption = badgeFont.boundingRectForFont.height + Theme.Space.xs * 2 + Theme.Space.s + 2
        let pad = max(caption, Self.handleOutset)
        let padded = rect.insetBy(dx: -pad, dy: -pad).intersection(bounds)
        return padded.isNull ? bounds : padded
    }

    // MARK: - Mouse

    /// A press in region mode either works the aspect-ratio control, accepts the pending
    /// selection, grabs part of it, or starts a new marquee — in that order.
    override func mouseDown(with event: NSEvent) {
        guard mode == .region else { return }
        let point = convert(event.locationInWindow, from: nil)

        // The lock control is a control, not a caption: a press inside it opens the ratio menu
        // instead of touching the selection (issue #263). Tested before everything else because
        // the badge is drawn just above the selection's top-left corner, where it overlaps the
        // outward half of the `.top` and `.topLeft` grip targets — and a press that opens a menu
        // must never also start a resize behind it. The circle is grown by one spacing step, the
        // way a small round control's hit area always is here.
        if let layout = badgeLayout(),
           layout.lockControl.insetBy(dx: -Theme.Space.xs, dy: -Theme.Space.xs).contains(point) {
            presentRatioMenu(at: point)
            return
        }

        // Everything below engages this display's selection, so this is the moment the controller
        // hands it over — and clears whatever another display was still holding.
        onSelectionClaimed?()

        if let selection = pendingSelection {
            // A double-click inside the rectangle is the mouse's Return (issue #322). The pointer
            // is already where the user is looking, and making them reach for the keyboard to
            // accept a rectangle they just framed with the mouse is the one part of two-phase
            // selection that would feel slower than the old commit-on-release.
            if event.clickCount >= 2, selection.contains(point) {
                commitPendingSelection()
                return
            }
            switch SelectionAdjustment.grab(at: point, of: selection) {
            case .handle(let handle):
                setPhase(.resizing(handle: handle))
            case .interior:
                setPhase(.moving(grabOffset: CGSize(
                    width: point.x - selection.minX,
                    height: point.y - selection.minY
                )))
            case .outside:
                // A press outside is a new marquee, never a cancel: it is the only way out of a
                // rectangle drawn in the wrong place that does not throw the capture away.
                setPhase(.drawing(anchor: point, previous: selection))
            }
        } else {
            setPhase(.drawing(anchor: point, previous: nil))
        }
        updateCursor(at: point)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        switch mode {
        case .window:
            // `mouseMoved:` is not delivered while a button is held, so keep the hover fresh from
            // the drag stream too — otherwise press-move-release picks the window under the
            // *press*, not the one under the cursor at release.
            onHoverMoved?(convertToAppKitGlobal(point))
        case .region:
            switch phase {
            case .idle, .adjusting:
                break
            case .drawing(let anchor, _):
                let rect = selectionRect(from: anchor, to: point)
                update(highlight: rect, readout: selectionReadout(for: rect))
            case .resizing(let handle):
                guard let selection = highlight else { return }
                let resize = SelectionAdjustment.resized(
                    selection,
                    handle: handle,
                    to: point,
                    within: bounds,
                    lock: AspectRatioLockStore.shared.lock
                )
                // Adopting the handle the resize hands back is mandatory, not tidiness: dragging a
                // grip past its anchor turns the rectangle inside out and the pointer is then
                // holding a *different* corner. Keeping the original would anchor the next event
                // to a corner the pointer has already crossed, and the rectangle jumps. See
                // `SelectionAdjustment.Resize`.
                setPhase(.resizing(handle: resize.handle))
                update(highlight: resize.rect, readout: selectionReadout(for: resize.rect))
            case .moving(let grabOffset):
                guard let selection = highlight else { return }
                // The delta is measured from where the *grab* should now be rather than from the
                // last event, so a rectangle held against a display border does not accumulate
                // the travel it could not use: bring the pointer back and the rectangle comes with
                // it, still under the same spot the user grabbed.
                let moved = SelectionAdjustment.moved(
                    selection,
                    by: CGSize(
                        width: point.x - grabOffset.width - selection.minX,
                        height: point.y - grabOffset.height - selection.minY
                    ),
                    within: bounds
                )
                update(highlight: moved, readout: selectionReadout(for: moved))
            }
            updateCursor(at: point)
        }
    }

    /// The selection a drag from `anchor` to `point` means right now.
    ///
    /// Unlocked, the *pointer* is clamped to `bounds`: the mouse keeps reporting once it leaves
    /// the display, and a selection is confined to the display the drag started on (see the note
    /// on `SelectionOverlayController`). Locked, `bounds` is handed to `AspectRatioLock`, which
    /// scales the whole rect down to fit instead — clamping the pointer first would bend the ratio
    /// the badge is promising, which is the one thing the lock exists to prevent.
    private func selectionRect(from anchor: CGPoint, to point: CGPoint) -> CGRect {
        guard let lock = AspectRatioLockStore.shared.lock else {
            return CaptureGeometry.rect(from: anchor, to: clampToBounds(point))
        }
        return lock.constrainedRect(from: anchor, to: point, within: bounds)
    }

    /// Releasing the mouse ends the *gesture*, never the capture (issue #322). Committing is
    /// Return's job, or a double-click's.
    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        switch mode {
        case .window:
            onWindowPicked?()
        case .region:
            switch phase {
            case .idle, .adjusting:
                break
            case .drawing(let anchor, let previous):
                finishMarquee(from: anchor, to: point, previous: previous)
            case .resizing, .moving:
                setPhase(.adjusting)
            }
            updateCursor(at: point)
        }
    }

    /// The end of a phase-one marquee: the rectangle lands in phase two, where it can still be
    /// moved, resized and ratio-locked, and waits there for Return.
    ///
    /// A drag too short to count is still a stray click, and what that means now depends on what
    /// was on screen before it. With nothing selected it is the original `clickWithoutDrag`
    /// cancel: clicking a full-screen scrim and expecting a capture out of it is not a gesture
    /// anyone makes, and leaving the user stuck under the overlay would be worse than an obvious
    /// exit. With a selection already pending it must **not** cancel — the press was a miss beside
    /// a rectangle the user has been working on, and throwing the whole capture away for it is the
    /// most destructive thing this phase could do. The rectangle is put back exactly as it was,
    /// which is the only reason `.drawing` carries `previous` at all.
    private func finishMarquee(from anchor: CGPoint, to point: CGPoint, previous: CGRect?) {
        let clamped = clampToBounds(point)
        guard hypot(clamped.x - anchor.x, clamped.y - anchor.y) >= Self.minimumDragDistance else {
            guard let previous else {
                setPhase(.idle)
                update(highlight: nil, readout: .none)
                onCancel?(.clickWithoutDrag)
                return
            }
            update(highlight: previous, readout: selectionReadout(for: previous))
            setPhase(.adjusting)
            return
        }
        let rect = selectionRect(from: anchor, to: point)
        update(highlight: rect, readout: selectionReadout(for: rect))
        setPhase(.adjusting)
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?(.rightClick)
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        switch mode {
        case .window:
            onHoverMoved?(convertToAppKitGlobal(point))
        case .region:
            updateCursor(at: point)
        }
    }

    /// `mouseMoved:` only arrives through a tracking area, and it has to stay `.activeAlways`:
    /// ShotSumo is an accessory app, so the overlay's window is not guaranteed to be the active
    /// app's key window at the instant the cursor moves.
    ///
    /// Installed in **both** modes since issue #322. Window-pick needs the stream to keep its
    /// hover fresh; region mode needs it to know which of nine zones the pointer is in, because
    /// phase two shows a different cursor for each and they all move with the rectangle.
    ///
    /// Enter/exit is deliberately *not* tracked: leaving this display does not clear the pick, the
    /// cursor has simply arrived on the next overlay, whose own `mouseMoved` re-broadcasts. Acting
    /// on exit would flicker the highlight off and on at every display boundary crossing.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: - Keyboard

    /// Esc and Return are handled from raw key codes rather than through `cancelOperation(_:)` /
    /// `insertNewline(_:)`: those paths only fire if the view routes key events through
    /// `interpretKeyEvents(_:)`, which this view has no other reason to do, and they are
    /// layout-dependent in a way a key code is not. `53` is `kVK_Escape`, `36` is `kVK_Return` and
    /// `76` is `kVK_ANSI_KeypadEnter` — the numeric keypad sends its own code, and a user who
    /// confirms with the keypad's Enter is not doing anything unusual.
    ///
    /// Esc cancels from either phase in one press. There is deliberately no "back to phase one"
    /// step: a press outside the rectangle already redraws it, so a second meaning for Esc would
    /// only make the escape hatch ambiguous.
    ///
    /// Return means "take what is under the pointer" in **both** modes (issue #340), which is a
    /// different destination in each. Region mode has a rectangle of its own to accept, so it goes
    /// to `commitPendingSelection()`. Window-pick has nothing local to accept — the pick is the
    /// *controller's* hover, the one piece of state no single display's view can see — so it
    /// reports `onWindowPicked` and lets the controller decide, which is exactly what `mouseUp`
    /// already does. Routing rather than finishing here is what keeps one commit path per mode:
    /// the key and the click land on the same `commitHoveredWindow()`, including its
    /// `.noWindowUnderCursor` cancel when the cursor is over bare desktop.
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53:
            onCancel?(.escape)
        case 36, 76:
            switch mode {
            case .window:
                onWindowPicked?()
            case .region:
                commitPendingSelection()
            }
        default:
            super.keyDown(with: event)
        }
    }

    /// ⌥ appends the point size to the badge while it is held (issue #259). Tracked from the
    /// modifier event rather than polled, so the badge changes the instant the key does — and the
    /// controller's monitor carries the same event to the displays that are not first responder.
    override func flagsChanged(with event: NSEvent) {
        setOptionHeld(event.modifierFlags.contains(.option))
        super.flagsChanged(with: event)
    }

    // MARK: - Cursor

    /// Window-pick keeps its declarative cursor rect; region mode has none and drives the cursor
    /// from the mouse stream instead (`updateCursor(at:)`).
    ///
    /// The two mechanisms do not mix. A cursor rect covering the whole view re-asserts itself on
    /// every mouse-moved AppKit routes through it, so it would stamp the crosshair back over a
    /// resize cursor as fast as `updateCursor(at:)` could set it. Phase two needs a different
    /// cursor for each of nine zones that move with the rectangle, so the imperative side wins
    /// there and the rect goes away; window-pick has one cursor for the whole display and keeps
    /// the cheaper mechanism.
    override func resetCursorRects() {
        guard mode == .window else { return }
        addCursorRect(bounds, cursor: .crosshair)
    }

    /// Shows the cursor for whatever is under `point` right now.
    ///
    /// `NSCursor.set()` and never `push()`/`pop()`: the controller pushes exactly one crosshair
    /// for the whole session (see `present()`), and that push is what covers the moments no view
    /// is reporting a pointer — before the first move, and on a display the pointer has not
    /// visited. `set()` changes the cursor that is *displayed* without touching the stack, so the
    /// single `pop()` in `dismiss` still balances that single `push()` exactly, however many
    /// thousand times this runs during a drag.
    private func updateCursor(at point: CGPoint) {
        guard mode == .region else { return }
        cursor(for: point).set()
    }

    private func cursor(for point: CGPoint) -> NSCursor {
        switch phase {
        case .drawing:
            return .crosshair
        case .resizing(let handle):
            return Self.resizeCursor(for: handle)
        case .moving:
            // Closed while the rectangle is actually being carried, open while it is merely under
            // the pointer — the grab/drag pair every draggable surface on macOS uses.
            return .closedHand
        case .idle, .adjusting:
            break
        }
        guard let selection = pendingSelection else { return .crosshair }
        switch SelectionAdjustment.grab(at: point, of: selection) {
        case .handle(let handle): return Self.resizeCursor(for: handle)
        case .interior: return .openHand
        case .outside: return .crosshair
        }
    }

    /// System frame-resize cursors, cached so a 120 Hz drag does not ask AppKit to vend one per
    /// event.
    ///
    /// `NSCursor.frameResize(position:directions:)` is the public API for this (macOS 15+, and the
    /// app's floor is 26), which matters: the diagonal resize cursors have no other public source,
    /// and the private `_windowResizeNorthEastSouthWest…` selectors that used to be the only way
    /// to get one are exactly the kind of thing App Review rejects a binary for. It also replaces
    /// `resizeLeftRight` / `resizeUpDown` on the edge handles, which Apple deprecated in favour of
    /// this call — those two are for dragging a *divider*, this is for resizing a *frame*, and a
    /// selection rectangle is a frame.
    private static var frameResizeCursors: [UInt: NSCursor] = [:]

    private static func resizeCursor(for handle: SelectionHandle) -> NSCursor {
        let position = frameResizePosition(for: handle)
        if let cached = frameResizeCursors[position.rawValue] { return cached }
        let cursor = NSCursor.frameResize(position: position, directions: .all)
        frameResizeCursors[position.rawValue] = cursor
        return cursor
    }

    /// The two vocabularies line up name for name, which is not a coincidence: `SelectionHandle`
    /// is spelled in screen terms (`.top` is `maxY`, the top of the display) precisely so this
    /// mapping is the identity and cannot be got subtly backwards.
    private static func frameResizePosition(for handle: SelectionHandle) -> NSCursor.FrameResizePosition {
        switch handle {
        case .topLeft: .topLeft
        case .top: .top
        case .topRight: .topRight
        case .left: .left
        case .right: .right
        case .bottomLeft: .bottomLeft
        case .bottom: .bottom
        case .bottomRight: .bottomRight
        }
    }

    // MARK: - Helpers

    private func clampToBounds(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX),
            y: min(max(point.y, bounds.minY), bounds.maxY)
        )
    }

    /// `value` held between `lower` and `upper`, tolerating an inverted pair — a badge wider than
    /// the display would otherwise produce `upper < lower` and a `min`/`max` sandwich that pins it
    /// to the wrong edge.
    private func clamp(_ value: CGFloat, lower: CGFloat, upper: CGFloat) -> CGFloat {
        min(max(value, lower), max(lower, upper))
    }

    /// View point (== this screen's local point) → AppKit global point.
    private func convertToAppKitGlobal(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x + frozen.frame.minX, y: point.y + frozen.frame.minY)
    }
}

// MARK: - Controller

/// Presents one overlay window per display, runs the interaction to completion, and tears the
/// windows down before returning.
///
/// **v1 limitation, deliberate:** a region selection is confined to the display the drag started
/// on. A cross-display marquee would have to composite two frozen frames of different scales into
/// one image and decide what to put in the L-shaped gap when the displays are not flush — that is
/// a feature, not a detail, and it is not what the old `screencapture -i` did either. The drag is
/// clamped to the starting display's bounds so the behaviour is predictable rather than truncated
/// at a surprising place.
@MainActor
final class SelectionOverlayController {

    private let mode: OverlayMode
    private let screens: [FrozenScreen]
    private let candidates: [PickableWindow]
    private let log: Logger

    private var overlays: [(window: SelectionOverlayWindow, view: SelectionOverlayView)] = []
    private var continuation: CheckedContinuation<SelectionOutcome, Never>?
    private var keyMonitor: Any?
    private var didPushCursor = false
    private var previousApp: NSRunningApplication?
    private var hovered: PickableWindow?
    /// The display holding the pending region selection (issue #322), or `nil` before the first
    /// marquee. Weak because `overlays` owns the views and this must not keep one alive past
    /// `dismiss`.
    private weak var regionOwner: SelectionOverlayView?

    /// Runs one overlay session. Returns only after every overlay window has been closed, so the
    /// caller can capture immediately without worrying about the overlay still being on screen.
    static func run(
        mode: OverlayMode,
        screens: [FrozenScreen],
        candidates: [PickableWindow],
        log: Logger
    ) async -> SelectionOutcome {
        let controller = SelectionOverlayController(mode: mode, screens: screens, candidates: candidates, log: log)
        return await controller.run()
    }

    private init(mode: OverlayMode, screens: [FrozenScreen], candidates: [PickableWindow], log: Logger) {
        self.mode = mode
        self.screens = screens
        self.candidates = candidates
        self.log = log
    }

    private func run() async -> SelectionOutcome {
        guard !screens.isEmpty else {
            log.error("overlay: no frozen displays — nothing to select on")
            return .cancelled(.noDisplays)
        }

        // Every region capture starts free unless the user asked for the lock to be kept
        // (`SettingsStore.rememberAspectRatio`, off by default). A ratio chosen for one screenshot
        // silently constraining the next unrelated one is what made a 4:3 read as the app being
        // hard-coded to 4:3 — and nothing is on screen before the first drag to say a lock is
        // engaged, so the surprise has no warning attached to it.
        //
        // Here rather than in `present()`, and before any overlay view is built: `badgeLayout()`
        // reads the store while it lays out, so clearing it afterwards would mean a badge briefly
        // laid out against a lock the capture has already dropped. Region mode only — it is the
        // one mode that has a lock at all, and clearing it out from under window-pick would be
        // reaching past this controller's own business.
        if mode == .region, !SettingsStore.rememberAspectRatio {
            AspectRatioLockStore.shared.set(nil)
        }

        let outcome: SelectionOutcome = await withCheckedContinuation { continuation in
            self.continuation = continuation
            present()
        }
        dismiss(outcome: outcome)
        return outcome
    }

    // MARK: - Presentation

    private func present() {
        previousApp = NSWorkspace.shared.frontmostApplication

        for frozen in screens {
            let view = SelectionOverlayView(frozen: frozen, mode: mode)
            let window = SelectionOverlayWindow(
                contentRect: frozen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            // Above the menu bar and the Dock. `.screenSaver` is the highest documented level a
            // normal app can use, and it is what the plan calls for: a selection overlay that the
            // Dock can slide out over would be worse than useless.
            window.level = .screenSaver
            window.isOpaque = true
            window.backgroundColor = .black
            window.hasShadow = false
            // Same reason `EditorWindowController` sets this: a programmatically created `NSWindow`
            // defaults to `isReleasedWhenClosed = true`, and that extra release is invisible to ARC
            // — `close()` while `overlays` still holds a strong reference is an over-release.
            window.isReleasedWhenClosed = false
            window.isMovable = false
            window.ignoresMouseEvents = false
            // Both modes need the mouse-moved stream since issue #322: window-pick to keep its
            // hover fresh, region mode to pick a cursor per grip in phase two.
            window.acceptsMouseMovedEvents = true
            // Belt and braces on top of the freeze-frame design: even the window-mode re-capture,
            // which does hit the live screen, cannot pick up the overlay if the system is not
            // allowed to read its content. (The overlay is torn down before that capture anyway.)
            window.sharingType = .none
            // Follow the user across Spaces without animating, stay out of ⌘` cycling, and remain
            // visible over an app that is in full screen.
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            window.contentView = view

            view.onSelectionCommitted = { [weak self] rect, intent in
                self?.finish(.region(displayID: frozen.displayID, selectionInScreenPoints: rect, intent: intent))
            }
            view.onCancel = { [weak self] reason in self?.finish(.cancelled(reason)) }
            view.onHoverMoved = { [weak self] global in self?.updateHover(at: global) }
            view.onWindowPicked = { [weak self] in self?.commitHoveredWindow() }
            view.onRatioLockChanged = { [weak self] in self?.broadcastRatioLockChange() }
            view.onSelectionClaimed = { [weak self, weak view] in
                guard let view else { return }
                self?.claimSelection(for: view)
            }

            window.orderFrontRegardless()
            overlays.append((window, view))
        }

        // Accessory apps do not get key events unless the app itself is active, and right after a
        // menu-bar click the previously frontmost app still is. Forced activation for the same
        // reason `AppController.openEditor` forces it — see the long note there.
        NSApp.activate(ignoringOtherApps: true)

        // Make the overlay under the cursor key so its view gets `keyDown` (Esc) straight away.
        let mouse = NSEvent.mouseLocation
        let target = overlays.first { $0.window.frame.contains(mouse) } ?? overlays.first
        target?.window.makeKeyAndOrderFront(nil)
        target?.window.makeFirstResponder(target?.view)

        // Global-ish crosshair. Pushed rather than relying on cursor rects alone: cursor rects are
        // per-window and stop applying the moment focus moves, and this overlay covers every pixel
        // of every display, so a stale arrow cursor would be visible and confusing.
        //
        // Region mode then refines it per pointer position (`SelectionOverlayView.updateCursor`),
        // which is a plain `NSCursor.set()` and touches no stack — this push stays the floor
        // everything falls back to, and the `pop()` in `dismiss` still balances this one call and
        // only this one, whatever phase two did in between.
        NSCursor.crosshair.push()
        didPushCursor = true

        installKeyMonitor()

        if mode == .window { updateHover(at: mouse) }

        log.info("""
            overlay: presented mode=\(String(describing: self.mode), privacy: .public) \
            displays=\(self.screens.count) candidates=\(self.candidates.count)
            """)
        for frozen in screens {
            log.debug("""
                overlay: display id=\(frozen.displayID, privacy: .public) \
                frame=\(NSStringFromRect(frozen.frame), privacy: .public) \
                image=\(frozen.image.width)x\(frozen.image.height) \
                modeScale=\(frozen.geometry.modeScale, format: .fixed(precision: 3)) \
                imageScale=\(frozen.scale, format: .fixed(precision: 3))
                """)
        }
    }

    /// Backstop for Esc: the view's `keyDown` handles it whenever an overlay is key, but an
    /// accessory app's activation is not guaranteed, and a stuck full-screen overlay with no way
    /// out is the worst possible failure mode here. Local (not global) — no Accessibility
    /// permission involved, it only sees events already routed to this process.
    ///
    /// It also carries ⌥ to every display (issue #259). Only one overlay is first responder, so a
    /// drag on any other display would never see `flagsChanged(with:)`; the modifier is passed
    /// through rather than swallowed, so the view's own override still fires where it applies.
    ///
    /// Return is the same story as Esc and for the same reason (issue #322): `claimSelection(for:)`
    /// moves key status to the display the rectangle is on, but an accessory app's activation is
    /// never a promise, and a pending selection that cannot be confirmed from the keyboard would
    /// strand the user exactly as a stuck overlay would. Routed to the owning view rather than
    /// finished here so that there is still one commit path, and passed through untouched when
    /// nothing is pending — Return over a bare scrim is not this monitor's business.
    ///
    /// In window-pick Return means the window under the cursor, the keyboard's spelling of the
    /// click (issue #340). It is handled *here* rather than only in the view because the hover is
    /// the controller's, and it is consumed unconditionally: unlike region's bare scrim there is
    /// no "nothing selected yet" state to hand the key on from — with no window under the cursor
    /// `commitHoveredWindow()` cancels with `.noWindowUnderCursor`, exactly as a click there does.
    ///
    /// ⌘C and ⌘S (issue #324) belong here and **nowhere else** — not in the view's own `keyDown`.
    /// ShotSumo has a real main menu with ⌘C/⌘S key equivalents (`EditorCommands`), and an editor
    /// window left open from an earlier capture can leave those commands enabled while this overlay
    /// is up. `NSMenu.performKeyEquivalent` would consume the keystroke before it ever reached a
    /// view's `keyDown` — a *local* monitor runs ahead of that dispatch, and returning `nil` here is
    /// what stops the menu from ever seeing it. Matched on `keyCode` rather than
    /// `charactersIgnoringModifiers`, exactly like Esc/Return above, so the physical key position
    /// stays stable across keyboard layouts.
    ///
    /// That promise is unconditional in **both modes** (issue #342 lifted the region-only
    /// restriction): **every** ⌘-bearing C or S is consumed, with a pending selection or a hovered
    /// window or without either, and whatever else is held down with it (issue #334). Return is
    /// the one exception, and only in region mode — Return over a bare scrim is a key the user may
    /// well mean for something else, whereas ⌘C during a capture never is; window-pick's Return has
    /// no such neutral state to hand it on from at all (issue #340).
    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            if event.type == .flagsChanged {
                self?.broadcastOptionHeld(event.modifierFlags.contains(.option))
                return event
            }
            // Matches `CanvasView.handleEditorKeyEquivalent`'s shape rather than the exact-equality
            // check this used to be: `.deviceIndependentFlagsMask` includes `.capsLock`, so with
            // Caps Lock engaged `== .command` would fail, the keystroke would fall through to
            // `default`, and it would reach the main menu's own Copy/Save — exactly the regression
            // this monitor exists to prevent. Require Command, explicitly exclude Option/Control,
            // and check Shift on its own rather than folding it into the equality.
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let bareCommand = flags.contains(.command)
                && !flags.contains(.option)
                && !flags.contains(.control)
                && !flags.contains(.shift)
            // What gets *swallowed* is wider than what gets acted on. `bareCommand` is the chord
            // that means copy or save; every other ⌘-bearing C or S — ⌥⌘C, ⇧⌘S, anything a stray
            // finger produces — is a keystroke the user aimed at this overlay, and handing it on
            // lets an editor window left open by an earlier capture act on it out of sight. So the
            // key position plus Command is enough to consume it, and only `bareCommand` does
            // anything with it (issue #334).
            let commandChord = flags.contains(.command)
            switch event.keyCode {
            case 53:
                self?.finish(.cancelled(.escape))
                return nil
            case 36, 76:
                // Window-pick has no per-display pending selection to consult and no reason to
                // pass anything through: the pick lives on the controller, so Return goes straight
                // to the same `commitHoveredWindow()` a mouse-up reaches — including its
                // `.noWindowUnderCursor` cancel over bare desktop, which is why there is no
                // "nothing hovered, hand it on" branch here to match region's (issue #340).
                //
                // This monitor runs ahead of window dispatch, so in practice it is the one that
                // acts and the view's own `keyDown` never sees the keystroke; the view's branch is
                // the backstop for the reverse case, an overlay that is key while this monitor is
                // gone. Should both ever fire for one press, `finish(_:)` nils the continuation on
                // the first, so the second is a no-op rather than a double resume.
                if self?.mode == .window {
                    self?.commitHoveredWindow()
                    return nil
                }
                guard let owner = self?.regionOwner, owner.hasPendingSelection else { return event }
                owner.commitPendingSelection()
                return nil
            // kVK_ANSI_C. Consumed in both modes now (issue #342), pending selection or hover or
            // not: with nothing to commit the chord is a deliberate silent no-op (issue #324's
            // step 6), not an invitation for something else to handle it. `commitPendingSelection`
            // and `commitHoveredWindow(intent:)` are each already a no-op without something to
            // commit, so that check lives there and not here.
            case 8 where commandChord:
                if bareCommand {
                    switch self?.mode {
                    case .window: self?.commitHoveredWindow(intent: .copy)
                    default: self?.regionOwner?.commitPendingSelection(intent: .copy)
                    }
                }
                return nil
            // kVK_ANSI_S — same shape, same reasoning as ⌘C above.
            case 1 where commandChord:
                if bareCommand {
                    switch self?.mode {
                    case .window: self?.commitHoveredWindow(intent: .save)
                    default: self?.regionOwner?.commitPendingSelection(intent: .save)
                    }
                }
                return nil
            default:
                return event
            }
        }
    }

    // MARK: - Cross-display badge state

    /// The ratio lock is one setting shared by every display's overlay (issue #263), so a choice
    /// made in one badge's menu has to repaint all of them — the controller owns cross-display
    /// state here exactly as it does the window-pick hover.
    private func broadcastRatioLockChange() {
        for overlay in overlays { overlay.view.ratioLockDidChange() }
    }

    private func broadcastOptionHeld(_ held: Bool) {
        for overlay in overlays { overlay.view.setOptionHeld(held) }
    }

    /// A press has engaged `view`'s region selection (issue #322). Exactly one selection exists at
    /// a time and it belongs to the display it was drawn on, so every other display's is dropped —
    /// the same shape as the ⌥ and ratio-lock broadcasts above, which is why this is a third case
    /// of the one mechanism rather than a second mechanism.
    ///
    /// Key status follows the selection. Everything that confirms or cancels from the keyboard —
    /// `keyDown`, and the cursor rects and responder chain around it — is per-window, and only one
    /// overlay can be key at a time; leaving it on the display the session happened to start on
    /// would mean Return did nothing after the user moved to a second monitor. `makeKey()` rather
    /// than `makeKeyAndOrderFront(_:)`: they are all already ordered front at the same level, and
    /// reordering them would be a change with no upside and a visible flicker for a cost.
    private func claimSelection(for view: SelectionOverlayView) {
        for overlay in overlays where overlay.view !== view {
            overlay.view.clearPendingSelection()
        }
        regionOwner = view
        guard let window = view.window, !window.isKeyWindow else { return }
        window.makeKey()
        window.makeFirstResponder(view)
    }

    // MARK: - Window pick

    /// Topmost candidate containing `global` (AppKit global points). `candidates` arrives already
    /// sorted front-to-back, so the first hit is the frontmost window under the cursor.
    private func updateHover(at global: CGPoint) {
        let pick = candidates.first { $0.frame.contains(global) }
        guard pick != hovered else { return }
        hovered = pick
        for overlay in overlays { overlay.view.setWindowHighlight(pick) }
    }

    /// `intent` defaults to `.editor`, which is what the click in `mouseUp` and the plain
    /// Return/keypad-Enter branch above both mean; the key monitor's ⌘C/⌘S branches (issue #342)
    /// are the only callers that pass `.copy`/`.save`, mirroring
    /// `SelectionOverlayView.commitPendingSelection(intent:)`'s own default on the region side.
    ///
    /// The `.noWindowUnderCursor` cancel is unchanged by any of this: over bare desktop ⌘C and ⌘S
    /// cancel exactly as Return and a click already do — there is nothing to finish either way.
    private func commitHoveredWindow(intent: CaptureIntent = .editor) {
        guard let hovered else {
            log.notice("overlay: click with no window under the cursor — cancelling")
            finish(.cancelled(.noWindowUnderCursor))
            return
        }
        finish(.window(hovered, intent: intent))
    }

    // MARK: - Completion

    /// Resumes the continuation exactly once. Several paths can race to finish (a mouse-up landing
    /// in the same run-loop turn as an Esc, say), and resuming a `CheckedContinuation` twice is a
    /// hard crash.
    private func finish(_ outcome: SelectionOutcome) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(returning: outcome)
    }

    private func dismiss(outcome: SelectionOutcome) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        regionOwner = nil

        if didPushCursor {
            NSCursor.pop()
            didPushCursor = false
        }

        for overlay in overlays {
            overlay.window.orderOut(nil)
            overlay.window.contentView = nil
            overlay.window.close()
        }
        overlays.removeAll()

        // Hand focus back on cancel: nothing is about to open, and leaving an accessory app
        // "active" with no windows makes the previously frontmost app look unfocused. On the
        // `.editor` commit path `AppController` activates for the editor moments later, so
        // restoring here would only cause a visible flicker.
        //
        // ⌘C/⌘S (issue #324, and #342 for window-pick) end the capture with no window either —
        // that is the whole point of the shortcut, staying where you were — so both modes need the
        // same hand-back as a cancel, not the editor's silence. `AppController` deliberately does
        // not call `NSApp.activate` for either intent; this is the only place that restores focus
        // for them.
        switch outcome {
        case .cancelled:
            previousApp?.activate()
        case .region(_, _, let intent) where intent != .editor:
            previousApp?.activate()
        case .window(_, let intent) where intent != .editor:
            previousApp?.activate()
        case .region, .window:
            break
        }
        previousApp = nil
    }
}
