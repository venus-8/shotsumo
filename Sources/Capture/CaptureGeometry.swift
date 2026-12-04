import AppKit
import CoreGraphics

// MARK: - The three coordinate spaces
//
// Interactive capture has to move a rectangle the user dragged with the mouse into the pixel grid
// of a captured `CGImage`, across displays that may sit at negative origins and run at different
// scales. Three different spaces meet here, and silently mixing two of them produces a crop that
// is plausible-looking but wrong — off by a screen height, or mirrored vertically, or drifting
// wider the further right the selection is. Every function below therefore names its input and
// output space explicitly, and every one of them is a pure `nonisolated` function so it can be
// reasoned about (and exercised headlessly) without a window server.
//
// 1. **AppKit global points** — `NSScreen.frame`, `NSEvent.mouseLocation`, and the frame of any
//    `NSWindow`. Origin is the **bottom-left** of the display carrying the menu bar; y grows
//    **up**; a display placed left of or below that one has a **negative** origin.
// 2. **CoreGraphics global points** — `CGDisplayBounds`, `kCGWindowBounds`, `SCDisplay.frame` and
//    `SCWindow.frame`. Origin is the **top-left** of that same display; y grows **down**.
// 3. **Image pixels** — a captured `CGImage`. Origin **top-left**, y grows down, and the whole
//    grid is `scale` times larger than the point space on a Retina panel.
//
// `SCWindow.frame`'s space is *not* documented (the macOS 26.5 SDK header says only "frame the
// CGRect for the SCWindow"), so it was established empirically on this machine on 2026-08-27:
// for every on-screen window at layer 0, `SCWindow.frame` was **byte-identical** to that same
// window's `kCGWindowBounds` from `CGWindowListCopyWindowInfo` — including a window sitting at
// `(-562, -1410)`, i.e. on a secondary display *above and left of* the built-in panel, where the
// AppKit and CoreGraphics conventions disagree in both axes. `SCDisplay.frame` likewise matched
// `CGDisplayBounds`, not `NSScreen.frame`. Conclusion: **space 2, CoreGraphics global points,
// top-left origin.** Do not "simplify" the conversion away.

/// Geometry of one attached display, snapshotted on the main actor (`NSScreen` is main-actor
/// bound) and then handed to the off-main capture code, which must not touch AppKit.
struct ScreenGeometry: Sendable, Equatable {
    let displayID: CGDirectDisplayID
    /// `NSScreen.frame` — **AppKit global points** (space 1 above).
    let frame: CGRect
    /// Native framebuffer size from `CGDisplayCopyDisplayMode` — **pixels**.
    let pixelSize: CGSize

    /// Pixels per point as reported by the display mode. Used for logging and as the sanity check
    /// against what a capture actually produced; the crop itself uses `FrozenScreen.scale`, which
    /// is measured from the delivered image (see there for why).
    var modeScale: CGFloat {
        CaptureGeometry.pixelScale(pixelWidth: pixelSize.width, pointWidth: frame.width)
    }

    /// Snapshot of every attached display's geometry.
    ///
    /// Main-actor because `NSScreen` is: `ScreenGeometry` exists precisely so the off-main capture
    /// code never has to reach back into AppKit. `NSScreen` is the source of the *frame* rather
    /// than `CGDisplayBounds` because the selection overlay's windows are AppKit windows and must
    /// be positioned in AppKit's coordinate space; a display whose `NSScreenNumber` is missing is
    /// skipped, since without a `CGDirectDisplayID` it can be neither captured nor matched to a
    /// selection.
    ///
    /// Two callers: `InteractiveCapture` freezes what this returns, and `LastRegionStore` asks it
    /// whether the display a remembered region was taken on is still attached (issue #199).
    @MainActor
    static func current() -> [ScreenGeometry] {
        NSScreen.screens.compactMap { screen -> ScreenGeometry? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let id = CGDirectDisplayID(number.uint32Value)
            guard let mode = CGDisplayCopyDisplayMode(id), mode.pixelWidth > 0, mode.pixelHeight > 0 else {
                return nil
            }
            // issue #243: `mode.pixelWidth`/`pixelHeight` report the display's native,
            // pre-rotation framebuffer — they do not swap on a 90°/270° rotated display, while
            // `screen.frame` above already does (`NSScreen` tracks `CGDisplayBounds`, which is
            // rotation-aware). See `CaptureGeometry.shouldSwapDimensions(forRotationDegrees:)`.
            var pixelWidth = mode.pixelWidth
            var pixelHeight = mode.pixelHeight
            if CaptureGeometry.shouldSwapDimensions(forRotationDegrees: CGDisplayRotation(id)) {
                swap(&pixelWidth, &pixelHeight)
            }
            return ScreenGeometry(
                displayID: id,
                frame: screen.frame,
                pixelSize: CGSize(width: pixelWidth, height: pixelHeight)
            )
        }
    }
}

/// A display plus the still image of it that the selection overlay is drawn on top of.
///
/// The whole interactive flow is **freeze-frame**: capture first, then let the user select on the
/// frozen picture. That removes a class of bug outright — the overlay cannot leak into its own
/// capture, there is no hide-then-capture race, and the crop is pixel-exact against the very image
/// the user was looking at rather than against whatever the screen happened to show a few frames
/// later.
struct FrozenScreen: Sendable {
    let geometry: ScreenGeometry
    /// Frozen full-display image, at native pixel size. Origin top-left (space 3).
    let image: CGImage

    var displayID: CGDirectDisplayID { geometry.displayID }
    /// AppKit global points.
    var frame: CGRect { geometry.frame }
    var imagePixelSize: CGSize { CGSize(width: image.width, height: image.height) }

    /// Pixels per point **measured from the image that was actually delivered**, not from the
    /// display mode.
    ///
    /// The two agree whenever the ScreenCaptureKit path succeeds, because that path explicitly
    /// configures `width`/`height` to the display-mode pixel size. They can disagree if the
    /// `screencapture -D` fallback ran and the display list shifted underneath it. Measuring from
    /// the image means the crop is always consistent with the bytes being cropped, which is the
    /// property that matters — a scale taken from the display mode while cropping a
    /// differently-sized image drifts progressively across the frame.
    var scale: CGFloat {
        CaptureGeometry.pixelScale(pixelWidth: imagePixelSize.width, pointWidth: frame.width)
    }
}

/// Pure coordinate conversions between the three spaces documented at the top of this file.
enum CaptureGeometry {

    /// Pixels per point: framebuffer width ÷ point width.
    ///
    /// Deliberately **not** `NSScreen.backingScaleFactor`, and deliberately not
    /// `CGDisplayPixelsWide` (which returns *points* on Retina — see `ScreenCapture`'s
    /// `nativePixelSize(of:)`, verified on this machine). `backingScaleFactor` is a flat 2.0 on
    /// every Retina panel, including one running a *scaled* mode where the real framebuffer/point
    /// ratio is not 2 (a 3024-pixel panel presented as 1470 points is 2.057). Capture is written at
    /// framebuffer size, so a crop computed with 2.0 would be correct at the left edge and off by
    /// tens of pixels at the right.
    nonisolated static func pixelScale(pixelWidth: CGFloat, pointWidth: CGFloat) -> CGFloat {
        guard pointWidth > 0, pixelWidth > 0 else { return 1 }
        return pixelWidth / pointWidth
    }

    /// Whether a display's `CGDisplayCopyDisplayMode` pixel width/height need to be swapped to
    /// match what that display is actually showing (issue #243).
    ///
    /// `CGDisplayCopyDisplayMode(id).pixelWidth`/`pixelHeight` report the panel's **native,
    /// pre-rotation** framebuffer size — on this codebase's machines they were never observed to
    /// swap when the display is rotated 90°/270° in System Settings. `CGDisplayBounds` and
    /// `NSScreen.frame` *do* swap in that case (they already account for `CGDisplayRotation`), so
    /// a rotated display's mode and its frame silently disagree in aspect ratio unless this is
    /// corrected first. Apple's headers are silent on this either way; the behaviour was
    /// corroborated externally by glfw/glfw#284 hitting the identical mismatch on the same API.
    /// Nobody on this project has a rotated external display, so this has not been observed
    /// directly here — only reasoned from the two call sites that feed on `pixelWidth`/
    /// `pixelHeight` (`ScreenGeometry.current()` below and `ScreenCapture.nativePixelSize(of:)`).
    ///
    /// Takes the *raw* rotation in degrees rather than a pre-classified enum so the normalisation
    /// and tolerance live in one pure, testable place: `CGDisplayRotation` returns a `Double`,
    /// comparing a `Double` for exact equality against `90`/`270` is fragile, and the input is
    /// normalised into `[0, 360)` first — macOS is only observed to report 0/90/180/270, but a
    /// negative or ≥360 reading is handled defensively rather than silently read as "no rotation".
    /// 180° is not a swap: portrait flipped upside down is still portrait.
    nonisolated static func shouldSwapDimensions(forRotationDegrees rotation: Double, tolerance: Double = 1) -> Bool {
        guard rotation.isFinite else { return false }
        var normalized = rotation.truncatingRemainder(dividingBy: 360)
        if normalized < 0 { normalized += 360 }
        return abs(normalized - 90) <= tolerance || abs(normalized - 270) <= tolerance
    }

    /// **CoreGraphics global points** (space 2: origin top-left of the menu-bar display, y down)
    /// → **AppKit global points** (space 1: origin bottom-left of that same display, y up).
    ///
    /// `menuBarDisplayHeightInPoints` is `CGDisplayBounds(CGMainDisplayID()).height` — the height
    /// of the display both spaces are anchored to, *not* the height of the display the rect is on.
    ///
    /// Verified 2026-08-27 on a dual-display setup with the secondary panel above and left of the
    /// built-in one: CoreGraphics reported it at `(-560, -1440, 2560, 1440)` while `NSScreen`
    /// reported `(-560, 956, 2560, 1440)`, and `956 - (-1440) - 1440 == 956`. ✓
    nonisolated static func appKitGlobalRect(
        fromCoreGraphicsGlobal rect: CGRect,
        menuBarDisplayHeightInPoints menuBarHeight: CGFloat
    ) -> CGRect {
        CGRect(
            x: rect.minX,
            y: menuBarHeight - rect.minY - rect.height,
            width: rect.width,
            height: rect.height
        )
    }

    /// **AppKit global points** → **points local to one screen** (origin at that screen's own
    /// bottom-left, y up).
    ///
    /// This is also, exactly, the coordinate space of a borderless `NSWindow` whose frame *is*
    /// `screenFrame` — so a point in the selection overlay's view and a screen-local point are the
    /// same number, which is why the overlay never has to think about global coordinates.
    /// Subtracting the origin is what handles a negative-origin screen correctly.
    nonisolated static func screenLocalRect(fromAppKitGlobal rect: CGRect, screenFrame: CGRect) -> CGRect {
        rect.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
    }

    /// Point form of `screenLocalRect(fromAppKitGlobal:screenFrame:)` — used for
    /// `NSEvent.mouseLocation`, which is AppKit global.
    nonisolated static func screenLocalPoint(fromAppKitGlobal point: CGPoint, screenFrame: CGRect) -> CGPoint {
        CGPoint(x: point.x - screenFrame.minX, y: point.y - screenFrame.minY)
    }

    /// **Screen-local points** (origin bottom-left, y up) → **image pixels** (origin top-left,
    /// y down) for a capture of that whole screen.
    ///
    /// Both a scale change and a vertical flip happen here; the flip is why the y term uses
    /// `maxY` rather than `minY`.
    nonisolated static func pixelRect(
        fromScreenLocal rect: CGRect,
        screenHeightInPoints screenHeight: CGFloat,
        scale: CGFloat
    ) -> CGRect {
        CGRect(
            x: rect.minX * scale,
            y: (screenHeight - rect.maxY) * scale,
            width: rect.width * scale,
            height: rect.height * scale
        )
    }

    /// Rounds a pixel rect **outward** to whole pixels and clamps it to `0..<pixelSize`.
    ///
    /// Outward (`CGRect.integral`) rather than nearest so the crop never loses a pixel the user
    /// dragged over. Returns `nil` when nothing at least 1×1 survives the clamp — a selection
    /// entirely off the captured framebuffer, which callers must treat as "no selection" rather
    /// than handing `CGImage.cropping(to:)` an empty rect (which returns `nil` anyway, but with no
    /// diagnosable reason).
    nonisolated static func integralPixelRect(_ rect: CGRect, clampedTo pixelSize: CGSize) -> CGRect? {
        guard rect.width > 0, rect.height > 0, pixelSize.width > 0, pixelSize.height > 0 else { return nil }
        let clipped = rect.integral.intersection(CGRect(origin: .zero, size: pixelSize))
        guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else { return nil }
        return clipped
    }

    /// The whole chain for a region selection: a marquee in the overlay view's points (which are
    /// this screen's local points) → the pixel rect to crop out of that screen's frozen image.
    nonisolated static func cropRect(forSelectionInScreenPoints selection: CGRect, on screen: FrozenScreen) -> CGRect? {
        let unclamped = pixelRect(
            fromScreenLocal: selection,
            screenHeightInPoints: screen.frame.height,
            scale: screen.scale
        )
        return integralPixelRect(unclamped, clampedTo: screen.imagePixelSize)
    }

    /// Upper bound `pixelLength(_:)` accepts. A 16K panel is 15360 px across and the largest
    /// framebuffer any Mac drives is well under half of this, so anything above it is not a
    /// measurement — it is a display or window frame that has gone wrong somewhere upstream.
    nonisolated static let maximumPixelLength: CGFloat = 100_000

    /// A point measurement scaled into a **pixel count**, or `nil` when the input is not something
    /// a framebuffer size can be made of.
    ///
    /// Exists because `Int(_:)` on a `Double`/`CGFloat` is a *trapping* conversion: `Int(.infinity)`
    /// and `Int(.nan)` do not produce a garbage number, they kill the process. The inputs this
    /// guards are not ours — `SCContentFilter.contentRect`, `SCWindow.frame` and
    /// `SCContentFilter.pointPixelScale` come from another process's window state via
    /// ScreenCaptureKit, and a window torn down mid-enumeration has been observed to report
    /// degenerate frames. Crashing the whole app because one background window was in a bad state
    /// while the user dragged a selection is the worst possible outcome; every call site here can
    /// instead skip that one window.
    ///
    /// Zero is a legitimate result (a genuinely empty rect) and is returned as `0` rather than
    /// rejected — callers that need at least one pixel apply their own `max(_, 1)`, which keeps the
    /// "what is a valid number" question separate from the "what does this API require" one.
    nonisolated static func pixelLength(_ value: CGFloat) -> Int? {
        guard value.isFinite, value >= 0, value <= maximumPixelLength else { return nil }
        return Int(value.rounded())
    }

    /// Normalised rect spanned by a drag from `a` to `b`, in whatever space both points are in.
    /// Dragging up-left is as valid as down-right, so the rect is built from the extremes rather
    /// than from a signed width/height.
    nonisolated static func rect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        )
    }
}
