import AppKit

/// Feedback for a capture that finishes with no editor window (issue #324): ⌘C and ⌘S commit the
/// pending selection straight to the clipboard or the output folder, so this toast is the only
/// signal the shot landed at all — the overlay is already gone by the time it appears.
///
/// A borderless, non-activating `NSPanel` rather than reusing anything window-controller-shaped:
/// there is no editor window to anchor a `HUDView` to on this path (that is the reason the path
/// exists), and the whole point of ⌘C/⌘S is that focus stays with whatever app was frontmost
/// before the capture — a panel that could become key or take a click would undo that on the spot.
/// `HUDView` itself is reused exactly as the editor's own toast uses it; only the presentation
/// around it is new.
@MainActor
enum CaptureToast {
    /// Same numbers as `EditorWindowController.showHUD`, so a capture that opens the editor and one
    /// that doesn't read as the same app rather than as two different affordances.
    private static let visibleSeconds = 1.6
    private static let fadeSeconds: TimeInterval = 0.3

    /// How far above the display's *visible* bottom edge the toast sits — `visibleFrame` already
    /// excludes the Dock, so this reads as anchored to the screen rather than fighting the Dock for
    /// the same strip of pixels.
    private static let bottomInset: CGFloat = Theme.Space.xxl

    /// The panel currently on screen, if any — a fire-and-forget toast has no window controller and
    /// no editor window keeping it alive, so something has to hold the one strong reference or
    /// `isReleasedWhenClosed = false` would still not save it: nothing would retain it at all.
    ///
    /// A second toast arriving before the first has finished fading replaces it outright (`show`
    /// orders the old one out immediately) rather than stacking two panels, the same "only one
    /// toast at a time" rule `EditorWindowController.showHUD` enforces by removing its own `hud`
    /// before installing a new one.
    private static var current: NSPanel?

    /// Shows `text` near the bottom of the display the pointer is currently on.
    ///
    /// That display, not the one the capture's pixels came from: `CaptureOutcome.image` carries a
    /// `CaptureIntent` but not a display id (the pixels and where to put a confirmation toast are
    /// different concerns), and the pointer's screen is the same approximation
    /// `EditorWindowController.init` already uses for "the display the user is looking at right
    /// now" — the overlay does not move the pointer, so it is still on the display the selection
    /// was made on.
    static func show(_ text: String, success: Bool) {
        current?.orderOut(nil)
        current = nil

        let hud = HUDView(text: text, showsSuccessTick: success, accessibilityIdentifier: "capture.hud")
        hud.translatesAutoresizingMaskIntoConstraints = false
        let size = hud.fittingSize
        hud.setFrameSize(size)

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        // Nothing in the toast is interactive, and the whole reason `AppController` doesn't
        // activate ShotSumo for ⌘C/⌘S is that focus stays exactly where it was — a panel that
        // could take a click would undo that for no benefit.
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // `AppController` deliberately leaves the previously frontmost app active for both
        // intents this toast serves — that is the entire point of the shortcut. An `NSPanel`'s
        // default `hidesOnDeactivate` is `true`, which would hide this the instant that happens,
        // i.e. before the user could ever see it. This is the one line standing between the toast
        // and never being visible.
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = hud
        panel.setFrame(frame(for: size), display: false)

        // Never `makeKeyAndOrderFront` — a non-activating panel wouldn't take key status anyway,
        // but `orderFrontRegardless()` is also what keeps this from nudging the space/full-screen
        // app it is floating over.
        panel.orderFrontRegardless()
        current = panel

        Task { @MainActor [weak panel] in
            try? await Task.sleep(for: .seconds(visibleSeconds))
            // If a later `show(_:success:)` has already replaced this toast, `current` no longer
            // points at it and `panel` (captured weakly) has already been ordered out above — nothing
            // left to fade.
            guard let panel, panel === current else { return }
            await NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = fadeSeconds
                panel.animator().alphaValue = 0
            }
            panel.orderOut(nil)
            if current === panel { current = nil }
        }
    }

    /// Centred horizontally on the display under the pointer, `bottomInset` above its visible
    /// frame's bottom edge, or anchored at the origin when no screen at all is available — the
    /// overlay having run at least once this session already implies there was a display, so this
    /// is a defensive fallback, not an expected path.
    private static func frame(for size: CGSize) -> CGRect {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else {
            return CGRect(origin: .zero, size: size)
        }
        return CGRect(
            x: visible.midX - size.width / 2,
            y: visible.minY + bottomInset,
            width: size.width,
            height: size.height
        )
    }
}
