import AppKit
import os

/// Keeps the document view centered in the viewport when it is smaller than the clip bounds in
/// either axis. AppKit's default anchors a too-small document to the bottom-left corner, which
/// leaves an asymmetric empty band (e.g. a wide gray gap above a fit-to-window capture); this
/// splits the slack evenly so the image sits centered at every magnification.
final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let documentView else { return rect }
        let docFrame = documentView.frame
        if rect.width > docFrame.width {
            rect.origin.x = (docFrame.width - rect.width) / 2.0
        }
        if rect.height > docFrame.height {
            rect.origin.y = (docFrame.height - rect.height) / 2.0
        }
        return rect
    }
}

/// Hairline that frames the editor's content area.
///
/// The content area *is* the capture (no reserved bands), so a dark screenshot over a dark
/// desktop leaves the window with no visible boundary at all: the window shadow does not read on
/// near-black pixels, and in light appearance macOS draws no border of its own. Two 1pt strokes —
/// light outside, dark just inside — mean one of them always contrasts with whatever sits on either
/// side of the edge, whatever the capture, the wallpaper and the system appearance are.
///
/// It overlays rather than insets: the strokes cover the outermost two points of the *preview* only.
/// Exports recomposite from the source image, so nothing drawn here can reach the PNG.
private final class WindowEdgeOverlay: NSView {
    /// The top edge is left open on purpose — the title-bar toolbar row above it is chrome of its
    /// own and already separates the window from the desktop.
    override func draw(_ dirtyRect: NSRect) {
        let outer = EditorWindowChrome.bottomCornerRadius(for: window)
        stroke(inset: 0.5, outerCornerRadius: outer, color: Theme.Color.windowEdgeLight)
        stroke(inset: 1.5, outerCornerRadius: outer, color: Theme.Color.windowEdgeDark)
    }

    /// Never intercepts a click: the canvas underneath owns the whole content area, including the
    /// two points of image the strokes sit on.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The window is layer-backed (the zoom badge asks for a layer, which propagates), and a
    /// layer-backed view is not redrawn on a bounds change by default — resizing the window would
    /// otherwise stretch the last stroked frame instead of restroking it.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    /// One rounded-bottom hairline, `inset` points inside the view's edges. The corner radius shrinks
    /// with the inset so the two strokes stay concentric with the window's rounded mask (issue #370).
    private func stroke(inset: CGFloat, outerCornerRadius: CGFloat, color: NSColor) {
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let radius = EditorWindowChrome.concentricCornerRadius(outer: outerCornerRadius, inset: inset)
        guard rect.width > radius * 2, rect.height > radius else { return }

        let cgPath = EditorWindowChrome.bottomEdgeStrokePath(in: rect, cornerRadius: radius)
        let path = NSBezierPath(cgPath: cgPath)
        path.lineWidth = 1
        color.setStroke()
        path.stroke()
    }
}

/// Editor window that always routes ⌘-shortcuts through the canvas (layout-independent key codes),
/// even when first responder is not the canvas.
final class EditorWindow: NSWindow {
    var onPerformKeyEquivalent: ((NSEvent) -> Bool)?
    /// Fired by `cancelOperation(_:)` below. Same shape as `onPerformKeyEquivalent`: the window owns
    /// the AppKit-level plumbing, the controller owns what "cancel" means.
    var onCancelOperation: (() -> Void)?
    /// Fired by `sendEvent(_:)` below for every event this window receives — the idle auto-close
    /// funnel (issue #283). Same shape as the two closures above: the window only reports that
    /// something happened, `EditorWindowController.noteInteraction()` decides what that means.
    var onAnyEvent: ((NSEvent) -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onPerformKeyEquivalent?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    /// `sendEvent(_:)` is AppKit's one dispatch point for every mouse and keyboard event this window
    /// is handed — clicks, drags, scrolls, key presses — regardless of which view in the window ends
    /// up handling it. That makes it the single funnel for "this window is being used" (issue #283),
    /// cheaper and more complete than hooking each view's event-handling methods individually, and
    /// with no risk of missing one that gets added later.
    override func sendEvent(_ event: NSEvent) {
        super.sendEvent(event)
        onAnyEvent?(event)
    }

    /// Esc closes the editor (issue #122), reached through two independent AppKit entry points that
    /// funnel into the same `requestCancel()` — belt and braces, because which one fires depends on
    /// first responder state that isn't fully verifiable from this codebase alone:
    ///
    ///  1. `cancelOperation(_:)` below. Esc is not a key equivalent `handleEditorKeyEquivalent` would
    ///     see — that method bails out unless `.command` is held — so it never reaches
    ///     `onPerformKeyEquivalent` above. Instead AppKit's own default `performKeyEquivalent(with:)`
    ///     (the `super` call above) is *documented* to special-case an unclaimed Escape by sending
    ///     `cancelOperation:` as an action starting at `firstResponder`, via `tryToPerform`. That is
    ///     the mechanism this repo cannot independently verify — `SelectionOverlay.swift`'s own Esc
    ///     handling deliberately avoids relying on it (see its `keyDown(with:)` comment), which is
    ///     exactly why entry point 2 exists here too.
    ///  2. `keyDown(with:)` below, using this repo's already-proven idiom from
    ///     `SelectionOverlay.swift`: match the raw key code (not `cancelOperation`/a character), which
    ///     works regardless of whether anything in the chain routes through `interpretKeyEvents(_:)`.
    ///
    /// Not a double-close hazard: AppKit runs `performKeyEquivalent(with:)` for a key-down event
    /// *before* dispatching `keyDown(with:)` to the responder chain, so for any single Esc press at
    /// most one of the two routes can still find the window open. If `cancelOperation` fires here, the
    /// window is already on its way to closing and no `keyDown` follows. If AppKit does not send
    /// `cancelOperation` for this event, `super.performKeyEquivalent(with:)` returns `false` and the
    /// same event falls through to `keyDown(with:)` next.
    ///
    /// Both guarded on `attachedSheet`: a sheet is its own `NSWindow` and becomes key while it's up,
    /// so this window stops receiving key events at all for as long as one is showing, and the
    /// sheet's own cancel control owns Esc. The `attachedSheet` check is a second line of defense on
    /// top of that: it guarantees a stray Esc can never close the editor out from under its own
    /// sheet — the save-folder chooser being the one that actually attaches here.
    override func cancelOperation(_ sender: Any?) {
        guard attachedSheet == nil else {
            super.cancelOperation(sender)
            return
        }
        requestCancel()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, attachedSheet == nil {
            requestCancel()
            return
        }
        super.keyDown(with: event)
    }

    /// The one place that decides what "cancel" means, reached by both AppKit entry points above.
    private func requestCancel() {
        onCancelOperation?()
    }
}

/// Hosts the editor: the canvas fills the whole content area, the annotation tools live in the
/// window's title-bar row (`EditorToolbar`), plus a corner zoom badge and a transient HUD toast.
///
/// The toolbar used to occupy a reserved strip under the scroll view, which forced a minimum window
/// width and left empty bands around a small capture. It is now an `NSToolbar` in the
/// title bar, so the content area is nothing but the screenshot and the window hugs the image —
/// down to a floor derived from the toolbar's own essential groups, below which it would collapse
/// them into the title bar's overflow menu instead (issue #173; see `minimumOpeningWidth`). The
/// canvas is a fixed-size document view inside an `NSScrollView` that owns all zoom
/// (magnification): large captures open fit-to-window (magnification < 1), small ones at 100% and
/// can be zoomed in. Zoom is driven by ⌘+ / ⌘- / ⌘0, trackpad pinch (`allowsMagnification`), and
/// reported live in the corner badge.
final class EditorWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    /// Same category as `Exporter`'s: the only thing this controller logs is on the export path.
    private static let log = Logger(subsystem: "app.shotsumo", category: "export")

    private let canvas: CanvasView
    private let scrollView = NSScrollView()
    /// The empty-canvas backdrop behind `scrollView` (issue #175) — see its own doc comment for
    /// why it is a sibling view rather than `scrollView.backgroundColor`.
    private let checkerboard = CheckerboardBackdropView()
    private let toolbar = EditorToolbar()
    /// Live "NN%" zoom readout — corner badge over the canvas, not a toolbar item.
    private let zoomBadge = NSTextField(labelWithString: "100%")
    /// KVO on `scrollView.magnification`, kept alive so the readout updates during gesture zoom too.
    private var magnificationObservation: NSKeyValueObservation?
    /// Guards the one-shot fit-to-window applied once the window is first laid out on screen.
    private var didInitialFit = false
    private var hud: HUDView?
    /// True while `hud` is showing the idle "closing in 1 minute" warning (issue #283) rather than
    /// an ordinary copy/save toast — the two share the one `hud` slot (only one toast is ever on
    /// screen), but only this one must survive past `HUDView`'s usual auto-fade and only this one
    /// is what `noteInteraction()` dismisses.
    private var isShowingIdleWarning = false
    /// When this window last saw activity — reset by `noteInteraction()`. Window creation counts as
    /// the first interaction, which is why this is seeded at `init` rather than left `nil`: a
    /// window nobody has touched yet is not "idle since the beginning of time", it is idle since it
    /// opened.
    private var lastInteraction = Date()
    /// The single timer currently armed for this window's idle auto-close — either "show the
    /// warning" or "close now", never both at once (see `scheduleIdleTimeout()`). `nil` while
    /// `SettingsStore.editorIdleCloseInterval` is `.never`.
    private var idleTimer: Timer?
    /// Pixels per point of the display the capture came from, reported by the capture pipeline
    /// rather than measured here (see `init`). Kept so the exporter can stamp the PNG's DPI without
    /// re-reading `NSScreen` at export time (which by then may be a different display entirely).
    ///
    /// **Deliberately not the factor the canvas was built with.** The canvas is sized from the
    /// *host* screen so that "100%" is one image pixel per device pixel where the window actually
    /// is; this is a property of the captured bytes. They agree whenever the capture and the editor
    /// share a display, and must not be swapped when they do not — see `init`.
    private let backingScale: CGFloat
    /// True while a copy/save is in flight. Exports run off the main actor now, so without this a
    /// double ⌘S would start two full-resolution recomposites that compete for CPU and race on the
    /// pasteboard / filename uniquifier. Ignoring the second trigger is the simplest correct policy:
    /// a double press is an accident, not a request for two files.
    /// Both edges matter to the menu bar — File ▸ Save and Edit ▸ Copy grey out for the duration —
    /// and they are enabled from a cached copy of `commandAvailability`, so the cache is told here
    /// rather than at each assignment.
    private var isExporting = false {
        didSet { EditorCommandState.setNeedsRefresh() }
    }
    /// True while the first-save folder chooser (issue #166) is on screen. Deliberately a separate
    /// flag from `isExporting`, not a fold-in: no export is in flight at this point — the whole
    /// point of `promptForOutputFolderThenSave()` running before `beginExport`'s snapshot is that
    /// nothing export-shaped has started yet, so setting `isExporting` here would be a lie about
    /// what's actually happening. Without a flag of its own, a second ⌘S arriving while the sheet
    /// is up would sail past the `isExporting` guard in `export(_:)` and call `beginSheetModal`
    /// again — AppKit queues the second panel rather than crashing, but two picks would then run
    /// two saves of the same capture. Relying on a modal sheet swallowing the key equivalent isn't
    /// something to build on: it's a document-modal sheet's incidental behavior today, not a
    /// documented guarantee.
    private var isChoosingOutputFolder = false

    var onClose: (() -> Void)?

    private static let zoomStep: CGFloat = 1.25

    /// - Parameters:
    ///   - image: the capture, at native pixel size.
    ///   - scale: pixels per point of the display the capture came from, straight from the capture
    ///     pipeline (`ScreenCapture.CapturedImage`). `unknownScale` (the default, and what the
    ///     `--uitest-editor` fixture path passes) means "no source display" and falls back to the
    ///     host screen resolved here.
    init(image: CGImage, scale: CGFloat = ScreenCapture.CapturedImage.unknownScale) {
        // **Two different scales, and they are not interchangeable.** The screen under the mouse
        // cursor — where the window opens, because that is where the user is looking, `NSScreen.main`
        // as the fallback — is not necessarily the screen the pixels came from: `.screen` and
        // `.display(id)` can capture a display the cursor is nowhere near, and the two can be
        // differently scaled.
        //
        //  * `hostScale` — the **host** screen's `backingScaleFactor`, and what the canvas and the
        //    opening window size are built from. This is what makes "100%" mean one image pixel per
        //    device pixel *on the display the window is actually on*, which is the only display the
        //    user can check it against. Using the capture's scale here instead renders a 2× capture
        //    at half physical size on a 1× monitor while the badge still claims 100%.
        //  * `backingScale` — the **captured** display's pixels per point, reported by the pipeline,
        //    and what the exported file's DPI stamp is derived from (`beginExport`). It is a fact
        //    about the bytes, so it must not drift with whichever monitor the window happens to sit
        //    on. It is also not `backingScaleFactor`: that reports a flat 2.0 on every Retina panel,
        //    including one in a scaled mode whose real framebuffer/point ratio is 2.057, which is
        //    exactly why `CaptureGeometry.pixelScale` exists and why the repo's rule is never to use
        //    `backingScaleFactor` for it. The `hostScale` fallback survives only for the one case
        //    with no source display at all: a fixture loaded off disk.
        //
        // On the common setup — capture and edit on the same display — the two are the same number,
        // which is why conflating them went unnoticed; on a mixed-scale setup each is wrong in the
        // other's place.
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let hostScale = screen?.backingScaleFactor ?? 2.0
        let backing = scale > 0 ? scale : hostScale
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        self.canvas = CanvasView(image: image, backingScaleFactor: hostScale)
        self.backingScale = backing

        // The content area is exactly the image: no reserved toolbar strip any more, so a small
        // capture opens in a window that hugs it. The screen clamp and centering are applied by
        // `fitWindowToImage` *after* the title-bar toolbar is installed, since only then does the
        // window's frame include the chrome the clamp has to account for.
        // `hostScale`, matching the canvas: this is a point size on the screen the window opens on.
        let imageSize = NSSize(width: CGFloat(image.width) / hostScale, height: CGFloat(image.height) / hostScale)

        let window = EditorWindow(
            contentRect: NSRect(origin: .zero, size: imageSize),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "ShotSumo"
        window.isReleasedWhenClosed = false
        // No `contentMinSize`: the old floor existed purely to keep the bottom pill from being
        // clipped, and setting one again would also cap how far the user can deliberately resize
        // the window down — the overflow menu is correct AppKit behaviour for a window the user
        // shrank on purpose (issue #173). The floor that DOES apply is opening-only: `init` widens
        // the frame `fitWindowToImage` builds, once, using `minimumOpeningWidth` below — nothing
        // stops a later manual resize from going narrower than it.
        // Window-level fallback: ⌘Z/C/S etc. work regardless of first responder and keyboard layout.
        window.onPerformKeyEquivalent = { [weak canvas] event in
            canvas?.handleEditorKeyEquivalent(event) ?? false
        }

        super.init(window: window)

        // No confirmation, even with annotations drawn: discarding on Esc is the same "just get out
        // of this" semantics as the selection overlay's own Esc cancel. `close()`, not a hand-rolled
        // teardown, so `windowWillClose` still runs the normal path (issue #122).
        window.onCancelOperation = { [weak self] in self?.close() }

        buildContent()
        toolbar.install(in: window)
        wireToolbar()
        fitWindowToImage(imageSize, on: visible)
        canvas.onRequestCopy = { [weak self] in self?.copyAction() }
        canvas.onRequestSave = { [weak self] in self?.saveAction() }
        canvas.onZoomIn = { [weak self] in self?.zoomIn() }
        canvas.onZoomOut = { [weak self] in self?.zoomOut() }
        canvas.onZoomFit = { [weak self] in self?.zoomToFit() }
        // Edit ▸ Undo / Redo are enabled from a cached copy of `commandAvailability`, so the cache
        // has to be told when the history moves. No `self` capture: the state resolves the key
        // window itself.
        canvas.onHistoryChange = { EditorCommandState.setNeedsRefresh() }
        // Idle auto-close (issue #283): any mouse/keyboard event this window receives restarts the
        // clock. Tool, colour and size changes are *also* wired explicitly in `wireToolbar()` below
        // — not because `sendEvent` misses toolbar clicks, but because those are the exact
        // interactions the issue calls out by name, and a callback that says so is worth having
        // even where the event funnel would already have caught it.
        window.onAnyEvent = { [weak self] _ in self?.noteInteraction() }

        window.delegate = self
        window.makeFirstResponder(canvas)

        // Reacts to *any* `UserDefaults.standard` write — the same coarse signal `ShotSumoApp`'s
        // menu content already uses to notice a hotkey rebind — because it is the only way an
        // already-open window finds out its idle interval changed in Preferences (issue #283:
        // "takes effect on already-open windows"). Re-arming from the current `lastInteraction` is
        // cheap and idempotent, so firing for something unrelated (a toolbar tap's own
        // `lastUsedTool` write, for one) is a harmless no-op rather than something worth filtering.
        // Selector-based, like `ActivationPolicy`'s observers, rather than the block form used
        // elsewhere: see that type's own comment for why a `@Sendable` block reaching main-actor
        // state through a `Notification` does not typecheck under Swift 6.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(userDefaultsDidChange),
            name: UserDefaults.didChangeNotification,
            object: nil
        )
        // Same selector-based pattern as above, for the same Swift 6 reason — repaints the
        // toolbar's lock badges the instant Pro access changes (a purchase or restore inside the
        // paywall, or a subscription lapsing), so an already-open window never needs to be closed
        // and reopened to see it (issue #344's acceptance).
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(accessDidChange),
            name: EditorAccess.accessDidChangeNotification,
            object: nil
        )
        scheduleIdleTimeout()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        magnificationObservation?.invalidate()
        // `idleTimer` itself is invalidated in `windowWillClose(_:)`, not here: `Timer` is not
        // `Sendable`, and this `deinit` runs nonisolated (a class deinit cannot be guaranteed to run
        // on the actor that isolates its properties, so Swift 6 does not allow touching a
        // non-`Sendable`-typed stored property here). `windowWillClose(_:)` always runs first in
        // practice — it is what drops this controller from `AppController.editors`, which is the
        // only strong reference keeping it alive — so the timer is already invalidated by the time
        // this runs.
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Layout

    /// Sizes the window so its content area *is* the capture at 100%, then centers it on the capture
    /// screen — shrinking only as far as that screen's `visibleFrame` demands.
    ///
    /// `setContentSize` is what makes a small capture hug: the resulting frame is the image plus
    /// whatever title-bar + toolbar chrome the window happens to have, with no reserved band to add.
    /// The clamp is then applied to the **frame**, not to a content size derived from a guessed chrome
    /// height — the frame is the thing that has to fit on screen, and clamping it means the content
    /// area simply gives up exactly the excess (the scroll view + `zoomToFit` absorb that).
    ///
    /// The opening-width floor (issue #173, `EditorToolbar.essentialGroupsMinimumWidth`) is applied
    /// here too, the same way: a small capture's frame is widened up to it — never past the screen
    /// — so the canvas gains empty side margins rather than the title-bar toolbar collapsing its
    /// essential groups into the `»` overflow menu. This is a one-shot floor on the frame this
    /// method builds, not a persistent constraint on the window — nothing here stops a later manual
    /// resize from going narrower (see the `init` comment next to `contentMinSize`).
    ///
    /// Centering is explicit rather than `window.center()`, which centers on the screen containing the
    /// window's current frame (the main display) instead of the screen the capture came from.
    private func fitWindowToImage(_ imageSize: NSSize, on visible: NSRect) {
        guard let window else { return }

        window.setContentSize(imageSize)
        var frame = window.frame
        frame.size.width = min(max(frame.width, minimumOpeningWidth), visible.width)
        frame.size.height = min(frame.height, visible.height)
        frame.origin = NSPoint(
            x: visible.midX - frame.width / 2,
            y: visible.midY - frame.height / 2
        )
        window.setFrame(frame, display: false)
    }

    /// Opening-width floor for the essential toolbar groups (issue #173) — a thin forward to
    /// `EditorToolbar.essentialGroupsMinimumWidth`, which does the actual measuring (see its own
    /// doc comment for how, and why a naive `fittingSize` sum was tried first and shipped wrong).
    /// Exposed here, rather than making tests reach into `EditorToolbar` directly, so a test can
    /// assert the window this controller built against the exact value production code used to
    /// build it, without duplicating which type owns the measurement.
    var minimumOpeningWidth: CGFloat { EditorToolbar.essentialGroupsMinimumWidth }

    private func buildContent() {
        guard let window else { return }

        let container = EditorContentContainerView()

        // The canvas is the scroll view's fixed-size document view; the scroll view applies zoom.
        // A centering clip view keeps a too-small document centered instead of bottom-left anchored.
        scrollView.contentView = CenteringClipView()
        scrollView.documentView = canvas
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.1
        scrollView.maxMagnification = 8.0
        scrollView.borderType = .noBorder
        // The empty-canvas backdrop (issue #175) is `checkerboard`, painted behind this scroll
        // view rather than through `backgroundColor` — see `CheckerboardBackdropView`'s doc
        // comment for why. This flat field was the first attempt: a plain, appearance-aware
        // `Theme.Color.ground`, on the claim that Shottr uses the same plain-field treatment. That
        // claim was wrong — checked against an actual Shottr screenshot, its backdrop is a quiet
        // checkerboard, not a flat field — and the owner rejected the flat field on sight for
        // reading as a yellow cast next to a real screenshot. The lesson: a design decision that
        // cites another app's behavior has to be checked against a screenshot of that app, not
        // recalled.
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        checkerboard.translatesAutoresizingMaskIntoConstraints = false

        // Zoom corner badge (top-right of the canvas area, just under the title-bar toolbar).
        zoomBadge.font = .monospacedSystemFont(ofSize: Theme.TypeSize.zoom, weight: .semibold)
        zoomBadge.textColor = Theme.Color.inkSoft
        zoomBadge.alignment = .center
        zoomBadge.toolTip = "Zoom"
        zoomBadge.drawsBackground = true
        zoomBadge.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.7)
        zoomBadge.isBezeled = false
        zoomBadge.isEditable = false
        zoomBadge.isSelectable = false
        zoomBadge.wantsLayer = true
        zoomBadge.layer?.cornerRadius = Theme.Radius.field
        zoomBadge.layer?.borderWidth = 1
        zoomBadge.layer?.borderColor = Theme.Color.line.cgColor
        zoomBadge.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        zoomBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        zoomBadge.translatesAutoresizingMaskIntoConstraints = false

        // The checkerboard is added first — it must sit behind the scroll view in z-order, since
        // it only ever shows through the margin the (now transparent) scroll view leaves around a
        // smaller-than-viewport document.
        container.addSubview(checkerboard)
        container.addSubview(scrollView)
        container.addSubview(zoomBadge)
        // Topmost: the edge hairline is the last thing painted over the content area.
        let edgeOverlay = WindowEdgeOverlay()
        edgeOverlay.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(edgeOverlay)
        window.contentView = container

        // The scroll view is the entire content area — the toolbar is window chrome now, so there is
        // no strip to subtract and nothing between the image and the window edge. The checkerboard
        // matches it exactly: same area, one layer further back.
        var constraints: [NSLayoutConstraint] = [
            checkerboard.topAnchor.constraint(equalTo: container.topAnchor),
            checkerboard.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            checkerboard.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            checkerboard.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            scrollView.topAnchor.constraint(equalTo: container.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            zoomBadge.topAnchor.constraint(equalTo: scrollView.topAnchor, constant: Theme.Space.m),
            zoomBadge.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor, constant: -Theme.Space.m),

            edgeOverlay.topAnchor.constraint(equalTo: container.topAnchor),
            edgeOverlay.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            edgeOverlay.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            edgeOverlay.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ]
        NSLayoutConstraint.activate(constraints)

        // Keep the readout in sync with every magnification change — gesture (live magnify) and
        // programmatic alike; NSScrollView is KVO-compliant for `magnification`.
        magnificationObservation = scrollView.observe(\.magnification, options: [.new]) { [weak self] _, _ in
            // KVO hands this back synchronously on whichever thread mutated the property, and
            // `magnification` is only ever mutated on the main thread here — by AppKit's own
            // live-magnify gesture handling (main run loop) and by this controller's main-actor zoom
            // methods. `assumeIsolated` states that fact instead of hopping through a `Task`, which
            // would leave the readout a frame behind the gesture.
            MainActor.assumeIsolated {
                self?.updateZoomLabel()
            }
        }
        updateZoomLabel()
    }

    private func wireToolbar() {
        toolbar.callbacks = EditorToolbar.Callbacks(
            onTool: { [weak self] tool in
                guard let self else { return }
                self.noteInteraction()
                self.canvas.currentTool = tool
            },
            onColor: { [weak self] color in
                guard let self else { return }
                self.noteInteraction()
                self.canvas.currentStyle.color = Theme.Annotation.cgColor(color)
            },
            // Stroke width only, as of issue #280 — the toolbar reports the ladder choice by
            // *index*, leaving the mapping from index to a width here, where the style being
            // written actually lives. This used to also carry the text tool's type size (the same
            // three buttons meant one or the other); that coupling is gone — `onTextSize` below is
            // the text tool's own, independent channel.
            onSize: { [weak self] index in
                guard let self, Theme.Stroke.all.indices.contains(index) else { return }
                self.noteInteraction()
                self.canvas.currentStyle.lineWidth = Theme.Stroke.all[index]
            },
            // The text tool's continuous caption size (issue #280), reported as an already-clamped
            // value rather than an index — see `EditorToolbar.Callbacks.onTextSize`.
            onTextSize: { [weak self] size in
                guard let self else { return }
                self.noteInteraction()
                self.canvas.currentStyle.fontSize = size
            },
            // The step tool's own size-ladder index (issue #277) — written into `stepSize`, never
            // `lineWidth`, which is exactly what keeps a badge's size from following the shape
            // tools' stroke width any more. See `EditorToolbar.Callbacks.onStepSize`.
            onStepSize: { [weak self] index in
                guard let self, Theme.Stroke.all.indices.contains(index) else { return }
                self.canvas.currentStyle.stepSize = Theme.Stroke.all[index]
            },
            onUndo: { [weak self] in self?.undoAction() },
            onRedo: { [weak self] in self?.redoAction() },
            onCopy: { [weak self] in self?.copyAction() },
            onSave: { [weak self] in self?.saveAction() }
        )
    }

    // MARK: - Actions

    @objc private func undoAction() { canvas.performUndo() }
    @objc private func redoAction() { canvas.performRedo() }

    @objc private func copyAction() { export(.copy) }
    @objc private func saveAction() { export(.save) }

    // MARK: - Main-menu actions

    /// Entry points for the main menu bar (issue #155 — see `EditorCommands` for the bar's shape).
    ///
    /// The menu items send these to `nil`, so AppKit resolves them through the key window's
    /// responder chain and finds this controller (first responder → … → window → window
    /// controller). Routing them that way rather than at a fixed target is what makes the items
    /// act on the editor the user is actually in when several are open, and what makes them do
    /// nothing at all — harmlessly — when Preferences is key or no window is.
    ///
    /// They funnel into the same `copyAction()` / `saveAction()` / `undoAction()` / `redoAction()`
    /// the toolbar buttons and the UITest bridge already use — one action path per verb, with no
    /// second copy of the export logic. They are `internal`, not `private`, only because
    /// `EditorCommands` needs `#selector` access to them.
    @objc func copyCapture(_ sender: Any?) { copyAction() }
    @objc func saveCapture(_ sender: Any?) { saveAction() }
    @objc func undoAnnotation(_ sender: Any?) { undoAction() }
    @objc func redoAnnotation(_ sender: Any?) { redoAction() }

    // MARK: - UITest entry points

    /// Called from the `--uitest-cmd-file` command bridge (see `AppDelegate`). XCUITest cannot
    /// reliably hit-test borderless `NSToolbar` icon buttons in the title-bar row, so the suite
    /// picks the tool through this instead and then performs a real mouse drag — the drag being
    /// the part that needs XCUITest at all.
    ///
    /// Tool selection is all that is left. `uitestUndo` / `uitestRedo` / `uitestCopy` / `uitestSave`
    /// stood beside it until issue #157: the in-process unit suite drives those verbs through the
    /// production main-menu entry points above (`undoAnnotation(_:)`, `copyCapture(_:)`, …), so a
    /// test-only alias for each is no longer carried.
    func uitestSelectTool(_ tool: Tool) {
        canvas.currentTool = tool
        // Keep the toolbar chrome in sync so a human watching the run sees the selection move.
        toolbar.setSelectedTool(tool)
    }

    // MARK: - Export

    /// Which destination the user asked for. Both share the entire expensive pipeline (recomposite +
    /// PNG encode) and differ only in where the bytes end up.
    private enum ExportKind: Sendable {
        case copy
        case save
    }

    /// Result of a finished export — just enough to drive the HUD back on the main actor.
    private enum ExportOutcome: Sendable {
        case copied
        case saved(URL)
        case failed(String)
    }

    /// Runs a copy/save without blocking the UI.
    ///
    /// Save has one extra step copy doesn't: there is no default output folder any more (issue
    /// #166), so a save with nothing resolved has to ask *before* anything else happens. That ask
    /// runs entirely before `beginExport`'s snapshot/`isExporting` bookkeeping — a cancel here must
    /// leave no export in flight and show no HUD, which is simplest if none of that bookkeeping has
    /// started yet rather than having to unwind it. `isChoosingOutputFolder` guards re-entry for
    /// exactly that window, the same way `isExporting` guards the export itself — see that flag's
    /// own comment for why the two are kept separate rather than folded into one.
    private func export(_ kind: ExportKind) {
        guard !isExporting, !isChoosingOutputFolder else { return }

        // A caption still being typed is already something the user wrote down, so an export has to
        // include it — losing a ⌘S to an open text field would be indefensible. Committing here
        // rather than inside `canvas.exportSnapshot` keeps that property a plain read; see its own
        // comment. A no-op when nothing is being typed, which is the usual case.
        canvas.commitTextSession()

        guard kind == .save else {
            beginExport(kind, folder: nil)
            return
        }

        switch SettingsStore.resolvedOutputFolder {
        case .resolved(let folder):
            beginExport(kind, folder: folder)
        case .neverChosen, .unavailable:
            promptForOutputFolderThenSave()
        }
    }

    /// Presents the folder chooser as a sheet over this window, then — only on a real pick —
    /// persists it and runs the save. `isChoosingOutputFolder` is set before the sheet goes up and
    /// cleared as soon as it resolves, on both the pick and the cancel path, so it never stays
    /// stuck true and `export(_:)`'s re-entry guard only ever covers the time the sheet is actually
    /// on screen. A cancel (`url == nil`) then simply returns: `isExporting` was never set for this
    /// attempt, so there is nothing to reset and nothing to show a HUD for.
    ///
    /// A *pick*, on the other hand, always saves — persisting it is allowed to fail, the save is
    /// not. See the fallback below: a ⌘S that produced a folder chooser, a folder, and then no file
    /// and no message is the one outcome this method must never have.
    private func promptForOutputFolderThenSave() {
        guard let window else { return }
        let reason: OutputFolderPicker.Reason
        if case .unavailable = SettingsStore.resolvedOutputFolder {
            reason = .unavailable
        } else {
            reason = .neverChosen
        }
        isChoosingOutputFolder = true
        OutputFolderPicker.presentAsSheet(over: window, reason: reason) { [weak self] url in
            guard let self else { return }
            isChoosingOutputFolder = false
            // The sheet being up is exactly the window not receiving events (issue #332) —
            // `evaluateIdleTimeout()` stalls the idle clock for as long as it's attached, but
            // nothing else advances `lastInteraction` while it's down either. Dismissal, pick or
            // cancel alike, is the interaction that has to restart the countdown, or a window left
            // idle just long enough before opening the picker closes moments after the sheet goes
            // away instead of getting the full interval back.
            noteInteraction()
            guard let url else { return }
            SettingsStore.outputFolder = url
            // Re-resolve rather than hand-building an `OutputFolder`: `needsSecurityScope` is
            // `fileprivate` to `SettingsStore` on purpose (see its own comment), so going back
            // through `resolvedOutputFolder` is the only sound way to get a bookmark-backed one
            // from here, and it keeps bookmark resolution in exactly one place.
            let folder: SettingsStore.OutputFolder
            if case .resolved(let resolved) = SettingsStore.resolvedOutputFolder {
                folder = resolved
            } else {
                // The setter swallows a `bookmarkData(options: .withSecurityScope)` failure, so
                // re-resolution can come back empty for a folder the user picked half a second
                // ago. Returning here is what that used to do, and it was the worst possible
                // outcome: no file, no HUD, no alert, nothing in the UI to say the ⌘S went
                // nowhere. The panel's grant is live for this process whatever the bookmark did,
                // so this save goes ahead against the picked URL — only the *memory* of the
                // choice is lost, and the next save asks again.
                Self.log.notice("save folder could not be remembered; saving into the picked folder for this run only")
                folder = SettingsStore.transientOutputFolder(url)
            }
            beginExport(.save, folder: folder)
        }
    }

    /// Shape of the hand-off, in order:
    ///  1. On the main actor: mark exporting, then take an immutable `ExportSnapshot` plus the two
    ///     plain values the background half needs. Snapshotting *here* is what makes a concurrent
    ///     edit harmless — nothing the background work reads can still change.
    ///  2. Off the main actor: recomposite at full resolution, PNG-encode, and (for save) write.
    ///  3. Back on the main actor: HUD for success *and* failure, and the Finder reveal.
    private func beginExport(_ kind: ExportKind, folder: SettingsStore.OutputFolder?) {
        isExporting = true

        let snapshot = canvas.exportSnapshot
        let scale = backingScale

        // Inherits the main actor (this method is main-actor isolated), so the completion half below
        // is already back on main; only `runExport` steps off.
        Task { [weak self] in
            let outcome = await Self.runExport(kind, snapshot: snapshot, scale: scale, folder: folder)
            // A closed window means nobody is left to show a HUD to; the export itself has already
            // completed (the file is on disk / the pasteboard is set), which is what matters.
            guard let self else { return }
            isExporting = false

            switch outcome {
            case .copied:
                // Auto-close is the default: once the window is gone nobody is left
                // to see the "Copied to clipboard" HUD, so skip it entirely rather than flash it
                // for a frame before teardown. `close()` runs the normal `windowWillClose` path
                // (same as ⌘W / the traffic-light button), so `onClose` teardown still fires.
                if SettingsStore.closeEditorAfterCopy {
                    close()
                } else {
                    showHUD("Copied to clipboard", success: true)
                }
            case .saved(let url):
                // NSWorkspace is UI: it must stay on the main actor, which this continuation is.
                // Reveal first — closing must not cancel it — then close, same as the copy branch
                // above: auto-close is the default, and once the window is gone nobody is left to
                // see the "Saved …" HUD, so skip it entirely rather than flash it for a frame.
                // `close()` runs the normal `windowWillClose` path (same as ⌘W / the traffic-light
                // button), so `onClose` teardown still fires.
                if SettingsStore.revealInFinderAfterSave {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                if SettingsStore.closeEditorAfterSave {
                    close()
                } else {
                    showHUD("Saved \(url.path)", success: true)
                }
            case .failed(let message):
                showHUD(message, success: false)
            }
        }
    }

    /// The expensive half, deliberately `nonisolated async`: such a function does **not** inherit the
    /// caller's actor, so this whole body — flatten, PNG encode, disk write — runs on a cooperative
    /// pool thread and never on the main actor. Every parameter is `Sendable` (see `ExportSnapshot`
    /// for why that is sound for the `CGImage`/`[Annotation]` transfer), and the intermediate
    /// `CGImage` never leaves this function. `folder` is `nil` for `.copy`, which never reads it, and
    /// always non-`nil` for `.save` — `export(_:)` above only calls in with a resolved folder.
    private nonisolated static func runExport(
        _ kind: ExportKind,
        snapshot: ExportSnapshot,
        scale: CGFloat,
        folder: SettingsStore.OutputFolder?
    ) async -> ExportOutcome {
        guard let flattened = snapshot.flattened() else {
            return .failed(kind == .copy ? "Copy failed" : "Save failed")
        }

        let image = flattened

        switch kind {
        case .copy:
            // Copy had no failure HUD at all before; a nil PNG encode used to fail silently, and
            // (issue #247) so did a pasteboard write that ran and returned `false`.
            return await Exporter.copyToPasteboard(image, scale: scale) ? .copied : .failed("Copy failed")
        case .save:
            // `folder` is guaranteed non-nil here — `export(_:)` never reaches `beginExport` with
            // `.save` until a folder has resolved (via `resolvedOutputFolder` or the chooser). The
            // guard is defensive, not a real branch: it fails the same way a bad write would rather
            // than crash on a contract `export(_:)` above is responsible for upholding.
            guard let folder else {
                return .failed("Save failed")
            }
            // Security-scoped access (when the folder came from a bookmark) is bracketed for
            // exactly this write — see `SettingsStore.OutputFolder.withAccess`.
            guard let url = folder.withAccess({ Exporter.save(image, to: $0, scale: scale) }) else {
                return .failed("Save failed")
            }
            return .saved(url)
        }
    }

    // MARK: - Zoom

    /// Magnification that fits the whole document in the viewport, capped at 1.0 so large captures
    /// shrink to fit while small ones stay at 100% (and are then zoomable IN, never auto-enlarged).
    private func fitMagnification() -> CGFloat {
        let docW = canvas.frame.width
        let docH = canvas.frame.height
        let viewport = scrollView.contentSize // viewport in points (independent of magnification)
        guard docW > 0, docH > 0, viewport.width > 0, viewport.height > 0 else { return 1.0 }
        return min(min(viewport.width / docW, viewport.height / docH), 1.0)
    }

    private func zoomToFit() {
        scrollView.magnification = fitMagnification()
        updateZoomLabel()
    }

    private func zoomIn() { setMagnificationCentered(scrollView.magnification * Self.zoomStep) }
    private func zoomOut() { setMagnificationCentered(scrollView.magnification / Self.zoomStep) }

    /// Clamp to the scroll view's limits and apply around the current viewport center (document
    /// coordinates), so zooming keeps the middle of what the user is looking at fixed.
    private func setMagnificationCentered(_ target: CGFloat) {
        let clamped = min(max(target, scrollView.minMagnification), scrollView.maxMagnification)
        let visible = scrollView.documentVisibleRect
        let center = CGPoint(x: visible.midX, y: visible.midY)
        scrollView.setMagnification(clamped, centeredAt: center)
    }

    private func updateZoomLabel() {
        zoomBadge.stringValue = "\(Int(round(scrollView.magnification * 100)))%"
        // Re-resolve theme colours when the system appearance may have changed.
        zoomBadge.textColor = Theme.Color.inkSoft
        zoomBadge.effectiveAppearance.performAsCurrentDrawingAppearance {
            zoomBadge.layer?.borderColor = Theme.Color.line.cgColor
        }
    }

    // MARK: - HUD

    /// - Parameter persistent: skips the usual 1.6s auto-fade. Only `showIdleWarning()` below asks
    ///   for this — see its own comment for why a warning nobody has reacted to yet must stay on
    ///   screen rather than disappear on a timer of its own.
    private func showHUD(_ text: String, success: Bool, persistent: Bool = false) {
        guard let content = window?.contentView else { return }
        hud?.removeFromSuperview()
        isShowingIdleWarning = false

        let view = HUDView(text: text, showsSuccessTick: success)
        view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(view)
        // Bottom of the canvas area, inset — the tools are up in the title bar now, so nothing here
        // can be covered by the toast and it stays clear of the window edge.
        NSLayoutConstraint.activate([
            view.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            view.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Theme.Space.m),
        ])
        hud = view

        guard !persistent else {
            isShowingIdleWarning = true
            return
        }

        Task { @MainActor [weak view] in
            try? await Task.sleep(for: .seconds(1.6))
            guard let view else { return }
            await NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.3
                view.animator().alphaValue = 0
            }
            view.removeFromSuperview()
        }
    }

    /// The one-minute warning (issue #283: "one minute before the deadline the window shows the
    /// existing HUD"). Deliberately **not** the ordinary `showHUD` fade: that HUD is a
    /// fire-and-forget confirmation nobody has to react to, but this one exists specifically so
    /// someone still at the keyboard can stop the close by doing anything at all — fading it after
    /// 1.6s the way copy/save does would make it invisible for most of the minute it needs to keep
    /// protecting unsaved work. It disappears exactly two ways: `noteInteraction()` dismisses it
    /// (any interaction cancels the warning, per the issue), or the window closes underneath it.
    private func showIdleWarning() {
        showHUD("Closing in 1 minute", success: false, persistent: true)
    }

    // MARK: - Idle auto-close (issue #283)

    /// One funnel for "this window was just used". Every interaction source calls this and nothing
    /// else resets the idle clock:
    ///  - `EditorWindow.onAnyEvent` — any mouse or keyboard event delivered to this window (a
    ///    stroke, a keystroke, a scroll, a click).
    ///  - `wireToolbar()`'s tool/colour/size/text-size callbacks.
    ///  - `windowDidBecomeKey(_:)` — the window gaining focus, even before any click lands inside it.
    private func noteInteraction() {
        lastInteraction = Date()
        dismissIdleWarning()
        scheduleIdleTimeout()
    }

    /// Takes the "closing in 1 minute" HUD down, if it is up — the one piece of `noteInteraction()`
    /// that `userDefaultsDidChange(_:)` also needs (issue #333): raising the configured interval, or
    /// picking Never, can make an already-shown warning stale without the window itself seeing any
    /// interaction at all. Deliberately does not touch `lastInteraction` — unlike `noteInteraction()`,
    /// neither call site here is the window actually being used.
    private func dismissIdleWarning() {
        guard isShowingIdleWarning else { return }
        isShowingIdleWarning = false
        hud?.removeFromSuperview()
        hud = nil
    }

    /// Arms the single timer this window's idle auto-close runs on, replacing whatever was
    /// previously armed. Called by `noteInteraction()` on every qualifying interaction, by
    /// `evaluateIdleTimeout()` below to arm the *next* deadline, and by `userDefaultsDidChange(_:)`
    /// when the configured interval itself changes — which is what makes that change reach a window
    /// already open (issue #283).
    ///
    /// Arms at `warnAt` normally, or at `closeAt` if the warning is already showing — reading
    /// `isShowingIdleWarning` rather than tracking two independent timers keeps exactly one `Timer`
    /// alive for this window at any moment, per the issue's own "each window owns its own timer".
    private func scheduleIdleTimeout() {
        guard let seconds = SettingsStore.editorIdleCloseInterval.seconds,
              let dates = EditorIdleTimeoutPolicy(interval: seconds).fireDates(from: lastInteraction) else {
            idleTimer?.invalidate()
            idleTimer = nil
            return // `.never` — no timer at all.
        }
        let target = isShowingIdleWarning ? dates.closeAt : dates.warnAt
        armIdleTimer(after: max(target.timeIntervalSinceNow, 0))
    }

    /// The one place that actually creates and arms `idleTimer`, invalidating whatever was
    /// previously armed first so exactly one `Timer` is ever alive for this window (per the issue's
    /// own "each window owns its own timer"). Factored out of `scheduleIdleTimeout()` so
    /// `evaluateIdleTimeout()`'s sheet bail-out (issue #332) can arm a fixed poll delay directly,
    /// without going through `scheduleIdleTimeout()`'s policy math — see that call site for why.
    private func armIdleTimer(after seconds: TimeInterval) {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            // `Timer.scheduledTimer` adds itself to the run loop of whoever called it — always
            // `RunLoop.main` here, since every call site above is already on the main actor — and
            // fires there, never off it. Same "already on the main thread, state it rather than hop
            // through a `Task`" situation as `magnificationObservation`'s KVO callback further up.
            MainActor.assumeIsolated {
                self?.evaluateIdleTimeout()
            }
        }
    }

    /// What the armed timer above actually fires into. Re-asks `EditorIdleTimeoutPolicy` for the
    /// current outcome from wall-clock time rather than assuming which deadline just passed — a
    /// `Timer` does not fire while the Mac is asleep, so a machine that slept through both the
    /// warning and the close instant must close on wake instead of silently doing nothing forever.
    private func evaluateIdleTimeout() {
        guard let seconds = SettingsStore.editorIdleCloseInterval.seconds else { return }
        // A sheet (the save-folder chooser, issue #332) makes this window neither key nor a
        // recipient of any event for as long as it's up, so `lastInteraction` stops advancing and
        // this timer would otherwise fire straight into `.close` and take the window out from under
        // its own sheet — exactly what `EditorWindow.cancelOperation`/`keyDown` already guard Esc
        // against for the same reason. `isChoosingOutputFolder` covers the moment before the sheet
        // is actually attached (`beginSheetModal` runs asynchronously; see that flag's own comment);
        // `attachedSheet` covers the sheet being up. Neither closing nor warning is right here — just
        // poll again shortly.
        //
        // Deliberately `armIdleTimer(after:)`, not `scheduleIdleTimeout()`: `lastInteraction` is
        // frozen while the sheet blocks events, so the policy's own fire date (`warnAt`/`closeAt`)
        // is already in the past here and would clamp to zero, firing again on the very next run
        // loop turn — an unbounded busy spin on the main run loop for as long as the sheet stays
        // open. `warningLeadTime` (60s) is reused as the poll interval rather than inventing a
        // second magic number; the exact cadence doesn't matter because the normal case never
        // waits on it — the picker's completion calls `noteInteraction()`, which re-arms from a
        // fresh `lastInteraction` the instant the sheet actually closes.
        guard !isChoosingOutputFolder, window?.attachedSheet == nil else {
            armIdleTimer(after: EditorIdleTimeoutPolicy.warningLeadTime)
            return
        }
        switch EditorIdleTimeoutPolicy(interval: seconds).outcome(lastInteraction: lastInteraction, now: Date()) {
        case .close:
            // Same path as ⌘W (`EditorCommands`' `performClose(_:)`) and every other auto-close in
            // this file: `close()` runs the normal `windowWillClose` path, so `onClose` teardown —
            // AppController dropping this controller from its registry — still fires.
            close()
        case .warn:
            showIdleWarning()
            scheduleIdleTimeout()
        case .none:
            // Only reachable if this fired early (timer coalescing) or a `UserDefaults` change
            // landed between arming and firing — reschedule against the current state rather than
            // assume either deadline is next.
            scheduleIdleTimeout()
        }
    }

    /// Reacts to *any* `UserDefaults.standard` write — see the `init` comment next to where this is
    /// registered for why a coarse, unfiltered signal is the right one here.
    @objc private func userDefaultsDidChange(_ notification: Notification) {
        // The interval itself may be exactly what just changed (issue #333): re-run the same pure
        // policy `evaluateIdleTimeout()` decides from, against wall-clock `now`, and take the "closing
        // in 1 minute" HUD down the moment it disagrees — raising the interval, or picking Never,
        // both make `.warn` no longer the answer. Computed before `scheduleIdleTimeout()` below so
        // that call re-arms from the now-current `isShowingIdleWarning`, not the stale one.
        let seconds = SettingsStore.editorIdleCloseInterval.seconds
        if EditorIdleTimeoutPolicy(interval: seconds).outcome(lastInteraction: lastInteraction, now: Date()) != .warn {
            dismissIdleWarning()
        }
        scheduleIdleTimeout()
    }

    /// See the observer registered in `init(image:scale:)` above. `refreshAccessChrome()` now also
    /// revalidates the toolbar's own selection against the new access state (issues #349, #350) —
    /// a non-`nil` result means the selection moved (a locked tool fell back, or a downgraded one
    /// recovered), and `CanvasView.currentTool` is what actually decides what a drag draws, so it
    /// has to follow the toolbar here or the two can silently disagree for the rest of the session
    /// (#349's exact bug: the toolbar's own chrome used to update while the canvas kept drawing
    /// with the old, now-locked tool).
    @objc private func accessDidChange(_ notification: Notification) {
        if let revalidated = toolbar.refreshAccessChrome() {
            canvas.currentTool = revalidated
        }
    }

    // MARK: - NSWindowDelegate

    /// First reliable point at which the window is laid out on screen and the scroll view has its
    /// real viewport size — apply the initial fit-to-window exactly once.
    func windowDidBecomeKey(_ notification: Notification) {
        // Gaining focus counts as an interaction (issue #283) even with no click inside the window
        // yet — e.g. ⌘` cycling back to an editor that was sitting idle in the background.
        noteInteraction()
        guard !didInitialFit else { return }
        didInitialFit = true
        zoomToFit()
    }

    func windowWillClose(_ notification: Notification) {
        idleTimer?.invalidate()
        idleTimer = nil
        onClose?()
    }

    // MARK: - Menu validation

    /// What this editor can do right now — the state behind every greyed-out editor item.
    ///
    /// Read from two places, deliberately: `validateMenuItem(_:)` below, for any menu AppKit
    /// resolves through the responder chain to this controller, and `EditorCommandState`, which is
    /// what the main menu bar's own items are disabled from — SwiftUI owns those items, so nothing
    /// consults the chain for them. One value, so the two paths cannot disagree.
    var commandAvailability: EditorCommandAvailability {
        EditorCommandAvailability(canExport: !isExporting, canUndo: canvas.canUndo, canRedo: canvas.canRedo)
    }

    /// Greys out editor items in any menu that reaches this controller through the responder chain.
    ///
    /// AppKit only asks this of the object it resolved the action to, so the "no editor window is
    /// key" case never reaches here — the chain simply finds nobody and disables the item.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        commandAvailability.allows(menuItem.action)
    }
}
