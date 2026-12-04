import AppKit
import CoreGraphics
import ImageIO
import os
import ScreenCaptureKit

/// Capture in one of several modes, behind a single entry point.
///
/// Interactive modes (`.region`, `.window`) are implemented **in-app** by `InteractiveCapture`:
/// every display is frozen with ScreenCaptureKit, the user selects on the frozen frames, and the
/// result is cropped (region) or captured window-isolated (window). They used to shell out to
/// `/usr/sbin/screencapture -i` / `-i -w`; that path is gone, and must not come back — it cannot be
/// spawned from an App-Sandboxed process (`deny mach-register com.apple.screencapture.interactive`),
/// and App Sandbox is mandatory for the Mac App Store.
///
/// Non-interactive modes (`.screen`, `.display`) prefer ScreenCaptureKit's one-shot
/// `SCScreenshotManager.captureImage`, which returns a `CGImage` directly — no process spawn,
/// no temp PNG, no double codec — and fall back to `screencapture -m` / `-D` on any SCK failure so
/// capture never regresses to a silent failure where the old path would have succeeded. Those two
/// non-interactive invocations *are* sandbox-legal, which is why the fallback survives.
///
/// `.repeatRegion` (issue #199) sits between the two: it is not interactive — nothing is shown and
/// nothing is waited on — but it goes through `InteractiveCapture` anyway, because re-shooting a
/// remembered rectangle *is* the region path with the selection step deleted, and duplicating the
/// freeze-and-crop half elsewhere is how the two would drift.
enum ScreenCapture {
    enum CaptureMode: Equatable {
        case region   // in-app rubber-band selection over a frozen frame
        case window   // in-app window pick over a frozen frame
        case screen   // immediate full-screen (main display)
        case display(CGDirectDisplayID)   // immediate full-screen (a specific display)
        /// Immediate re-capture of an already-selected rectangle (issue #199) — the region path
        /// with no selection step. The rectangle travels in the mode rather than being read from
        /// `LastRegionStore` down here, so this type keeps knowing nothing about app state: the
        /// caller resolves it on the main actor (see `AppController.captureLastRegion()`).
        case repeatRegion(LastRegion)
    }

    /// A successful capture: the pixels, plus the pixels-per-point of the display they were taken
    /// from.
    ///
    /// The scale travels with the image because nothing downstream can recover it afterwards. The
    /// editor used to derive it from `NSScreen.backingScaleFactor` of whichever display the mouse
    /// happened to be on, which is wrong twice over: for `.screen`/`.display` the cursor need not be
    /// on the captured display at all, and `backingScaleFactor` is a flat 2.0 even in a scaled
    /// Retina mode whose real framebuffer/point ratio is 2.057 (see `CaptureGeometry.pixelScale`,
    /// which is the repo's rule for this number). Both mistakes stamp the exported file's DPI wrong,
    /// and only the capture pipeline knows the right answer — so it says it here rather than leaving
    /// the editor to guess.
    ///
    /// This is a fact about the *captured* bytes, and is deliberately **not** what the editor sizes
    /// its window and canvas from — those follow the display the window opens on, so that "100%"
    /// stays one image pixel per device pixel where the user can see it. See
    /// `EditorWindowController.init(image:scale:)`.
    struct CapturedImage: Sendable {
        let image: CGImage
        /// Framebuffer pixels per point on the source display, or `unknownScale` when the pipeline
        /// could not establish it (the display vanished between the grab and the lookup). Callers
        /// must treat `unknownScale` as "use your own fallback", never as a real ratio.
        let scale: CGFloat

        /// Sentinel for "the pipeline does not know". Zero rather than `nil` so the field stays a
        /// plain `CGFloat` at every call site; every consumer already has to guard `scale > 0`
        /// against a nonsensical value anyway.
        static let unknownScale: CGFloat = 0
    }

    /// Result of one `capture(_:)` call. Replaces a plain `CGImage?` (issue #159) so the two things
    /// that used to collapse into the same `nil` — the user backing out on purpose, and the
    /// pipeline genuinely breaking — are distinguishable at the call site instead of only in the
    /// log.
    enum CaptureOutcome: Sendable {
        /// The capture succeeded. `intent` is what the user wants done with it — open the editor
        /// (what every path does by default), or finish straight to the clipboard/output folder,
        /// which only the region and window-pick overlays' ⌘C/⌘S can ask for (issues #324, #342;
        /// see `CaptureIntent`). Deliberately not a field on `CapturedImage`: that type is the
        /// pixels and their scale, a fact about the bytes, and has no business carrying what the
        /// user wants done with them.
        case image(CapturedImage, intent: CaptureIntent)
        /// The user backed out on purpose (Esc, right-click, a click that never cleared the drag
        /// threshold, or a window-pick click with nothing under the cursor). Callers should stay
        /// silent — this is not an error.
        case cancelled
        /// Something in the pipeline actually broke. Callers should tell the user, naming what
        /// went wrong via `reason`.
        case failed(CaptureFailureReason)
    }

    /// Why a capture attempt failed, distinct enough that an alert can name the failing stage
    /// instead of one generic "something went wrong." `Equatable` purely so
    /// `InteractiveCapture.captureOutcome(forCancelReason:)` is assertable in
    /// `ShotSumoUnitTests` without pattern-matching every case by hand.
    enum CaptureFailureReason: Sendable, Equatable {
        /// Every display failed to freeze (SCK *and* the `screencapture` fallback both failed for
        /// each one), so the interactive selector had nothing to show a selection on.
        case noDisplaysAvailable
        /// *Some* of the attached displays froze and at least one did not — or, for a repeat
        /// capture, the single display the remembered rectangle lives on. The capture is refused
        /// rather than continued (issue #248): an overlay drawn over a partly frozen desktop leaves
        /// the failed display live behind no scrim, so the user would be selecting on a picture
        /// that is only true for some of the screen.
        case displayUnavailable
        /// The window picker had nothing to offer: `SCShareableContent` failed, timed out, or came
        /// back without a single pickable window. Showing the overlay anyway (issue #248) puts the
        /// user in front of a frozen desktop where no window can ever highlight and every click is
        /// a cancel, with nothing to say why.
        case noWindowsAvailable
        /// The frozen frame(s) came up, but the user's rectangle could not be turned into a pixel
        /// crop — the resolved display vanished, the crop rect came back empty, or cropping the
        /// frozen image itself failed.
        case regionUnavailable
        /// The user picked a window, but neither the isolated-window capture nor the frozen-frame
        /// crop fallback produced an image for it.
        case windowUnavailable
        /// A non-interactive (`.screen`/`.display`) grab failed: SCK *and* the `screencapture`
        /// fallback both failed.
        case screenUnavailable
    }

    private static let log = Logger(subsystem: "app.shotsumo", category: "capture")

    /// Builds the `screencapture` argument list for a **non-interactive** full-display grab.
    /// `nil` means "the main monitor" and maps to `-m`; a display id maps to `-D <index>`.
    ///
    /// Returns `nil` when a display id *was* asked for but is no longer in the active list. That is
    /// deliberately not the same as asking for no display in particular: falling back to `-m` there
    /// would hand the caller the **main** display's pixels labelled as the requested display, which
    /// is silently wrong in every direction it travels — `freezeAllDisplays` would pair those pixels
    /// with another display's `ScreenGeometry` and crop the user's selection out of the wrong
    /// picture, and `.display(id)` would return a screenshot of a monitor nobody asked about. No
    /// image at all is the honest answer, and every caller already has a `nil` path that reports
    /// `.screenUnavailable` / skips the display.
    ///
    /// Verified against this machine's `screencapture` man page / `-h` usage (macOS 26.5):
    /// `-m` captures only the main monitor immediately, non-interactively; `-D <display>` captures
    /// the display specified, 1-indexed into the active display list (`-D 1` is the main display,
    /// `-D 2` the secondary, etc. — confirmed by testing: `-D 1` produced a valid full-screen PNG).
    /// Cursor: neither `-m` nor `-D` includes `-C`, so the cursor is *not* in the PNG (man page:
    /// "`-C` Capture the cursor as well … Only allowed in non-interactive modes").
    ///
    /// There is deliberately no interactive branch here. `-i` / `-i -w` were removed for the Mac
    /// App Store — see this type's doc comment — and re-adding them would make the app
    /// unshippable, not merely non-sandboxed.
    private static func arguments(displayID: CGDirectDisplayID?, path: String) -> [String]? {
        guard let displayID else { return ["-m", path] }
        // The display vanished (e.g. unplugged between the freeze starting and this call) — refuse
        // rather than pass screencapture a stale index or substitute the main display.
        guard let index = activeDisplayIndex(of: displayID) else { return nil }
        return ["-D", "\(index)", path]
    }

    /// 1-based index of `id` in the current active display list, matching `-D`'s indexing
    /// (`-D 1` = main display). `nil` if `id` is no longer active.
    private static func activeDisplayIndex(of id: CGDirectDisplayID) -> Int? {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return nil }

        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &displays, &count)

        guard let zeroBased = displays.firstIndex(of: id) else { return nil }
        return zeroBased + 1
    }

    /// Resolves the `CGDirectDisplayID` for a non-interactive mode.
    /// `.screen` tracks `screencapture -m` ("main monitor") via `CGMainDisplayID()`.
    private static func targetDisplayID(for mode: CaptureMode) -> CGDirectDisplayID? {
        switch mode {
        case .screen:
            return CGMainDisplayID()
        case .display(let id):
            return id
        case .region, .window, .repeatRegion:
            return nil
        }
    }

    /// Looks up the `SCDisplay` whose `displayID` equals `id`.
    ///
    /// Mapping verified against ScreenCaptureKit SDK header `SCShareableContent.h` (macOS 26.5
    /// SDK): `SCDisplay.displayID` is documented as "the CGDirectDisplayID for the SCDisplay"
    /// (`@property (readonly) CGDirectDisplayID displayID`). Cross-checked on this machine by
    /// printing `SCShareableContent.displays.map(\.displayID)` next to `CGGetActiveDisplayList`
    /// — both lists carried the same ids (`1` built-in, `2` Studio Display).
    private static func scDisplay(matching id: CGDirectDisplayID, in content: SCShareableContent) -> SCDisplay? {
        content.displays.first { $0.displayID == id }
    }

    /// Native pixel size of a display — the size `screencapture` actually writes, and what
    /// `captureViaSCK` configures `SCStreamConfiguration.width`/`height` to.
    ///
    /// Verified on this machine (built-in "Looks like 1470×956" Retina + Studio Display):
    /// `CGDisplayPixelsWide`/`High` return the *point* size (1470×956), while
    /// `CGDisplayCopyDisplayMode(id).pixelWidth/pixelHeight` return the framebuffer size
    /// (2940×1912) that both `screencapture -m` and a correctly-configured SCK capture produce.
    /// `SCDisplay.width`/`height` are also in points (SDK: "width, in points"). Prefer the
    /// display-mode pixel size so editor window sizing and DPI stamping stay correct.
    ///
    /// **This is the call site issue #243 is actually about.** The display-mode pixel size does
    /// not swap on a rotated display (see `CaptureGeometry.shouldSwapDimensions(forRotationDegrees:)`
    /// for the full reasoning), and this value goes straight into the `SCStreamConfiguration`
    /// ScreenCaptureKit is asked to fill — a wrong aspect ratio here is a mis-shaped capture
    /// request, not merely a mis-logged sanity check (contrast `ScreenGeometry.modeScale`, which
    /// is logging-only). Never observed directly: nobody on this project has a rotated external
    /// display, so what SCK actually did with a mismatched config *before* this fix is unverified.
    private static func nativePixelSize(of id: CGDirectDisplayID) -> (width: Int, height: Int)? {
        guard let mode = CGDisplayCopyDisplayMode(id) else { return nil }
        var w = mode.pixelWidth
        var h = mode.pixelHeight
        guard w > 0, h > 0 else { return nil }
        if CaptureGeometry.shouldSwapDimensions(forRotationDegrees: CGDisplayRotation(id)) {
            swap(&w, &h)
        }
        return (w, h)
    }

    /// Thrown by `withDeadline(_:_:)` when the operation it is running outlives its timeout.
    /// Callers treat it exactly like any other capture failure: there is nothing to retry inside
    /// the pipeline, only a fallback path to take or a failure to report.
    struct TimeoutError: Error, Equatable {}

    /// How long any one ScreenCaptureKit attempt gets before the capture gives up on it
    /// (issue #245).
    ///
    /// Same order as `screencaptureTimeout` below, and there for the same reason: SCK talks to the
    /// window server, a wedged window server is exactly the situation these calls have to survive,
    /// and every capture runs under `AppController.capture`'s `isCapturing` flag. An await that
    /// never returns therefore does not lose one screenshot — it leaves `isCapturing` true and
    /// silently disables the hotkey, the menu item and every other capture entry point for the
    /// rest of the session, with nothing on screen to explain it. Nothing legitimate comes close
    /// to this bound: freezing a 5K panel takes tens of milliseconds.
    static let sckTimeout: Duration = .seconds(10)

    /// Runs `operation` with an upper bound on how long the **caller** waits for it, throwing
    /// `TimeoutError` once that bound is reached.
    ///
    /// **Unstructured on purpose.** The obvious shape — race the operation against `Task.sleep`
    /// inside a `withThrowingTaskGroup` — cannot deliver a deadline here: a task group awaits every
    /// child before it returns, so a child stuck in a call that ignores cancellation holds the
    /// group open long past its own timeout, which is precisely the case this exists for.
    /// ScreenCaptureKit's `async` entry points are completion-handler bridges — cancelling the task
    /// that awaits one does not unblock it — so the only thing a caller can actually do is stop
    /// waiting.
    ///
    /// The losing task is therefore **abandoned, not stopped**: it keeps running to completion in
    /// the background and whatever it eventually produces is discarded. Nothing survives the
    /// deadline except that one in-flight window-server call, which would have been in flight
    /// either way. `work.cancel()` below is a courtesy to operations that *are* cancellable, not
    /// something SCK honours.
    ///
    /// `Task { }` rather than `Task.detached { }`: the work belongs to the caller's priority and
    /// task-local context, and only its *structure* — the parent scope waiting on it — is what has
    /// to be given up.
    static func withDeadline<T: Sendable>(
        _ timeout: Duration,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let outcome = OneShotSignal<Result<T, any Error>>()

        let work = Task {
            do {
                outcome.signal(.success(try await operation()))
            } catch {
                outcome.signal(.failure(error))
            }
        }
        // Cancelled on the normal path so a pending timer does not linger after every capture.
        let deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            outcome.signal(.failure(TimeoutError()))
        }

        let result = await outcome.wait()
        deadline.cancel()
        work.cancel()
        return try result.get()
    }

    /// One-shot ScreenCaptureKit capture of a whole display. Returns `nil` on any failure so
    /// the caller can fall back to `screencapture`.
    private static func captureViaSCK(displayID: CGDirectDisplayID) async -> CGImage? {
        do {
            // Both SCK awaits sit inside **one** deadline rather than carrying one each: neither
            // `SCShareableContent` nor `SCContentFilter`/`SCStreamConfiguration` is `Sendable`, so
            // they cannot cross a `@Sendable` closure boundary and the sequence cannot be split up
            // — and a single bound on the whole attempt is what the caller actually needs anyway,
            // since it is the total wait that holds `isCapturing`.
            return try await withDeadline(sckTimeout) { () async throws -> CGImage? in
                // `excludingDesktopWindows: false` keeps wallpaper + desktop icons, matching
                // `screencapture -m`/`-D`. `onScreenWindowsOnly: true` is the usual shareable set.
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = scDisplay(matching: displayID, in: content) else {
                    log.notice("SCK: no SCDisplay for id=\(displayID, privacy: .public) — falling back to screencapture")
                    return nil
                }
                guard let pixelSize = nativePixelSize(of: displayID) else {
                    log.notice("SCK: no display mode for id=\(displayID, privacy: .public) — falling back to screencapture")
                    return nil
                }

                // Whole-display filter; empty exclusion list includes every window + desktop.
                let filter = SCContentFilter(display: display, excludingWindows: [])

                // `captureImage(contentFilter:configuration:)` takes `SCStreamConfiguration`
                // (macOS 14+). Defaults are 1920×1080 — always set width/height to the native pixel
                // size. `showsCursor` defaults to YES in the SDK; set NO to match screencapture
                // without `-C` (see `arguments(displayID:path:)`).
                let config = SCStreamConfiguration()
                config.width = pixelSize.width
                config.height = pixelSize.height
                config.showsCursor = false
                // `screencapture` embeds the *captured display's* own profile, so ask SCK for that
                // display's color space rather than assuming a wide-gamut panel — on a non-P3
                // display a hardcoded Display P3 would tag the image with a profile screencapture
                // never embeds. A display whose space has no CF name (raw device ICC) is left on
                // the SCK default, which already embeds the device ICC — the closest available
                // match.
                if let colorSpaceName = CGDisplayCopyColorSpace(displayID).name {
                    config.colorSpaceName = colorSpaceName
                }

                return try await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: config
                )
            }
        } catch is TimeoutError {
            log.error("""
                capture path=sck result=timeout id=\(displayID, privacy: .public) \
                timeoutSeconds=\(sckTimeout.components.seconds, privacy: .public)
                """)
            return nil
        } catch {
            log.notice("SCK capture failed: \(error.localizedDescription, privacy: .public) — falling back to screencapture")
            return nil
        }
    }

    /// How long the `screencapture` child gets before it is killed and the capture reported as
    /// failed. It normally exits in well under a second even on a 5K panel, so this is a deadlock
    /// backstop rather than a budget: nothing legitimate reaches it.
    private static let screencaptureTimeout: Duration = .seconds(10)

    /// Shells out to `/usr/sbin/screencapture` for a **non-interactive** full-display grab — the
    /// fallback when SCK fails. `displayID == nil` grabs the main display (`-m`).
    ///
    /// Suspends (rather than blocking a thread) until the child process exits: the exit is
    /// delivered through `Process.terminationHandler`, bridged into `async` by a continuation.
    ///
    /// **The wait is bounded**, and that bound is load-bearing rather than defensive tidiness. This
    /// function sits under `AppController.capture`'s `await`, which holds `isCapturing` for its
    /// duration; a child that never exits would therefore not merely lose one screenshot, it would
    /// leave `isCapturing` true and silently disable the hotkey, the menu item and every other
    /// capture entry point for the rest of the session, with nothing on screen to explain it. A
    /// hung `screencapture` is not hypothetical — it talks to the window server, and a window
    /// server that is wedged (a display waking, a GPU reset) is exactly when the fallback path runs.
    private static func captureViaScreencapture(displayID: CGDirectDisplayID?) async -> CGImage? {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("shotsumo-\(UUID().uuidString).png")

        guard let arguments = arguments(displayID: displayID, path: tmp.path) else {
            log.error("""
                capture path=screencapture result=display-unresolvable \
                id=\(String(describing: displayID), privacy: .public)
                """)
            return nil
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = arguments

        // Set by the timeout path below, read by the termination handler. Ordering, which is the
        // whole reason this flag exists: the timeout path sets it *before* `terminate()`, and the
        // handler runs only once the child is actually gone, so by the time the handler reads it the
        // value is already there. On the timeout path this function has long since returned and its
        // `defer` has unlinked `tmp` — but `screencapture` can create or finish writing that file
        // *after* the unlink, leaving an orphan in `NSTemporaryDirectory()` that nothing would ever
        // clean up. The handler is the only moment at which the child is known to be finished with
        // it. On the normal path the flag is false, so the handler never touches the file the code
        // below is about to read.
        let timedOut = OSAllocatedUnfairLock(initialState: false)

        // The handler must be installed before `run()`, otherwise a fast-exiting process can
        // terminate before it is set and the exit would never be signalled.
        //
        // issue #250: this function returns as soon as `exit.wait()` resolves, which on the
        // timeout path is well before the child has actually exited — `process.terminate()` below
        // only *asks* it to. `process` is a local variable, so once this function returns nothing
        // else keeps it retained unless the closure below does. The closure captures `process`
        // itself and clears the property once it has run, which is a deliberate, self-breaking
        // retain cycle: `process` keeps this closure alive (as its `terminationHandler`), and the
        // closure keeps `process` alive right back, so the pair survives exactly as long as
        // Foundation needs to actually reap the child and invoke the handler — no longer, no
        // shorter — without this file depending on an unstated guarantee that a fire-and-forget
        // `Process` outlives its own termination on its own.
        let exit = OneShotSignal<Bool>()
        process.terminationHandler = { _ in
            exit.signal(true)
            if timedOut.withLock({ $0 }) {
                try? FileManager.default.removeItem(at: tmp)
            }
            // Referencing `process` (rather than only the handler's own `_` parameter) is what
            // makes this closure capture it — see the comment above `exit`'s declaration. Clearing
            // the property afterwards breaks the cycle so the pair still deallocates normally
            // instead of leaking one `Process` per fallback capture.
            process.terminationHandler = nil
        }
        do {
            try process.run()
        } catch {
            // Nothing was spawned, so the termination handler can never fire — clear it and bail.
            process.terminationHandler = nil
            log.error("capture path=screencapture result=spawn-failed \(error.localizedDescription, privacy: .public)")
            return nil
        }

        // From here on a temp file may exist whatever happens, including the timeout path below,
        // where `screencapture` may have written a partial PNG before being killed. This covers
        // everything written *before* the function returns; a write that lands after it is the
        // termination handler's job (see `timedOut` above), and the two overlapping is harmless —
        // both removals are `try?`.
        defer { try? FileManager.default.removeItem(at: tmp) }

        // The deadline races the exit. `OneShotSignal` is what makes that safe: both producers go
        // through it and only the first one to arrive is delivered, so the continuation underneath
        // is resumed exactly once no matter how the two interleave. Cancelling the timer on the
        // normal path keeps a 10 s task from lingering after every fallback capture.
        let deadline = Task {
            do { try await Task.sleep(for: screencaptureTimeout) } catch { return }
            exit.signal(false)
        }
        let exitedOnItsOwn = await exit.wait()
        deadline.cancel()

        guard exitedOnItsOwn else {
            // Before `terminate()`, so the handler cannot observe it unset: the `defer` below is
            // about to unlink a file the child may still be writing, so the handler has to take
            // over the cleanup once the child is really gone. See the flag's declaration above.
            timedOut.withLock { $0 = true }
            // SIGTERM, not SIGKILL: screencapture handles it and tears down its window-server
            // connection, and we are about to delete whatever it wrote anyway.
            process.terminate()
            log.error("""
                capture path=screencapture result=timeout \
                id=\(String(describing: displayID), privacy: .public) \
                timeoutSeconds=\(screencaptureTimeout.components.seconds, privacy: .public)
                """)
            return nil
        }

        // On failure, screencapture writes no file (or a zero-byte one). We read the bytes into
        // memory (rather than building the image source from the URL) because CGImageSource
        // decodes lazily — a file-backed source would still be reading from `tmp` at draw time,
        // after the `defer` above has already deleted it.
        //
        // `kCGImageSourceShouldCacheImmediately` forces the PNG decode to happen right here, on this
        // background call, instead of at the editor's first `draw()` on the main thread — on a 5K
        // capture that lazy decode is a visible first-frame stall when the window opens. This does
        // not reintroduce any file dependency: the source is backed by the in-memory `data`, so the
        // decoded image stays valid after `defer` deletes `tmp`.
        let decodeOptions = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary

        let fm = FileManager.default
        guard fm.fileExists(atPath: tmp.path),
              let attrs = try? fm.attributesOfItem(atPath: tmp.path),
              (attrs[.size] as? Int ?? 0) > 0,
              let data = try? Data(contentsOf: tmp),
              !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions)
        else {
            return nil
        }
        return image
    }

    /// Full-display grab of one display, SCK first and `screencapture -D` second.
    ///
    /// Internal rather than `private` for exactly one caller: `InteractiveCapture` needs the freeze
    /// frame for every display, and it needs it through *this* path. Duplicating the SCK
    /// configuration there instead would let the two copies drift — and the configuration is where
    /// the non-obvious parts live (native pixel size from the display mode, cursor off, the
    /// display's own colour profile).
    static func captureDisplay(_ id: CGDirectDisplayID) async -> CGImage? {
        let start = DispatchTime.now()
        if let image = await captureViaSCK(displayID: id) {
            log.info("""
                capture path=sck mode=freeze id=\(id, privacy: .public) \
                \(image.width)x\(image.height) \
                durationMs=\(elapsedMs(since: start), format: .fixed(precision: 1))
                """)
            return image
        }
        log.notice("capture path=screencapture-fallback mode=freeze id=\(id, privacy: .public)")
        guard let image = await captureViaScreencapture(displayID: id) else {
            log.error("capture path=screencapture mode=freeze id=\(id, privacy: .public) result=failed")
            return nil
        }
        log.info("""
            capture path=screencapture mode=freeze id=\(id, privacy: .public) \
            \(image.width)x\(image.height) \
            durationMs=\(elapsedMs(since: start), format: .fixed(precision: 1))
            """)
        return image
    }

    /// Runs one capture and reports what happened: an image at native pixel resolution, a
    /// deliberate cancel, or a genuine failure (see `CaptureOutcome`). For the interactive modes
    /// this suspends until the user finishes or cancels the in-app selector; `.screen`/`.display`
    /// return as soon as the grab is done. Safe to call from any context, including the main actor
    /// — nothing here blocks a thread.
    static func capture(_ mode: CaptureMode) async -> CaptureOutcome {
        // Give the just-dismissed menu-bar menu time to fully close so it isn't caught in the shot.
        // A suspension, not a thread block, so the caller's thread stays free.
        //
        // This now applies to the interactive modes too, and it is not cosmetic there: the in-app
        // selector is freeze-frame (it captures *first*, then lets the user select on the still),
        // so an open menu would be baked into the frozen picture and could then be cropped out of
        // it. The old `screencapture -i` path did not need the wait because it captured after the
        // user's selection.
        try? await Task.sleep(for: .seconds(0.25))

        switch mode {
        case .region:
            return await InteractiveCapture.region()

        case .window:
            return await InteractiveCapture.window()

        case .repeatRegion(let region):
            return await InteractiveCapture.repeatRegion(region)

        case .screen, .display:
            if let displayID = targetDisplayID(for: mode) {
                let start = DispatchTime.now()
                if let image = await captureViaSCK(displayID: displayID) {
                    let scale = await capturedScale(displayID: displayID, image: image)
                    log.info("capture path=sck mode=\(String(describing: mode), privacy: .public) \(image.width)x\(image.height) scale=\(scale, format: .fixed(precision: 3)) durationMs=\(elapsedMs(since: start), format: .fixed(precision: 1))")
                    // `.screen`/`.display` never go through the overlay, so there is no ⌘C/⌘S to
                    // honour — always `.editor` (issue #324).
                    return .image(CapturedImage(image: image, scale: scale), intent: .editor)
                }
                log.notice("capture path=screencapture-fallback mode=\(String(describing: mode), privacy: .public)")
            }
            // `.screen` falls back to `-m` (main monitor) rather than to its resolved id, keeping
            // the fallback's semantics identical to the mode's definition.
            let fallbackID: CGDirectDisplayID?
            if case .display(let id) = mode { fallbackID = id } else { fallbackID = nil }

            let start = DispatchTime.now()
            guard let image = await captureViaScreencapture(displayID: fallbackID) else {
                log.error("capture path=screencapture mode=\(String(describing: mode), privacy: .public) result=failed")
                return .failed(.screenUnavailable)
            }
            let scale = await capturedScale(displayID: fallbackID, image: image)
            log.info("capture path=screencapture mode=\(String(describing: mode), privacy: .public) \(image.width)x\(image.height) scale=\(scale, format: .fixed(precision: 3)) durationMs=\(elapsedMs(since: start), format: .fixed(precision: 1))")
            return .image(CapturedImage(image: image, scale: scale), intent: .editor)
        }
    }

    /// Pixels per point of the display a whole-display grab came from.
    ///
    /// `nil` id means the main display, matching what `-m` and `targetDisplayID(for: .screen)` both
    /// mean. Measured from the **delivered image** against `NSScreen`'s point width rather than from
    /// `CGDisplayCopyDisplayMode(id).pixelWidth`, for the same reason `FrozenScreen.scale` is: the
    /// two agree whenever the SCK path succeeded (it configures the capture *to* the display-mode
    /// pixel size), and where they can disagree — the `screencapture` fallback ran while the display
    /// list was shifting — the number that keeps the editor's window sizing and DPI stamp consistent
    /// with the bytes it is actually showing is the one taken from those bytes.
    ///
    /// Returns `CapturedImage.unknownScale` when the display is no longer in `NSScreen.screens`, so
    /// the editor falls back to its own resolution rather than being handed a fabricated ratio.
    private static func capturedScale(displayID: CGDirectDisplayID?, image: CGImage) async -> CGFloat {
        let id = displayID ?? CGMainDisplayID()
        guard let geometry = await ScreenGeometry.current().first(where: { $0.displayID == id }) else {
            return CapturedImage.unknownScale
        }
        return CaptureGeometry.pixelScale(pixelWidth: CGFloat(image.width), pointWidth: geometry.frame.width)
    }

    private static func elapsedMs(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }

    /// True if this process currently has effective Screen Recording permission.
    static var hasScreenRecordingPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// Triggers the system permission prompt. The grant only takes effect after ShotSumo is
    /// relaunched (a macOS requirement), so callers must not expect the current run to gain
    /// access. Despite the name, this is safe to call on every denied capture, not just the
    /// first: once macOS has a decision on file for this app, `CGRequestScreenCaptureAccess()`
    /// is a silent no-op rather than a second prompt — and it's the *only* API that
    /// (re-)registers the app in System Settings › Privacy & Security › Screen & System Audio
    /// Recording, which matters when that row has gone missing without the decision resetting
    /// (see the call site in `AppController.capture()`, issue #144). `@discardableResult`
    /// because most callers only care about the re-registration side effect; returns
    /// `CGRequestScreenCaptureAccess()`'s result so callers that do care (e.g. for logging) can
    /// see it.
    @discardableResult
    static func requestScreenRecordingPermission() -> Bool { CGRequestScreenCaptureAccess() }
}

/// One-shot delivery of a value to an awaiting task, with more than one producer allowed to race
/// for it.
///
/// Two callers, both races the type system cannot arbitrate. `Process.terminationHandler` fires on
/// a thread of Foundation's choosing, at a time we do not control — possibly *before* the awaiting
/// side has even suspended — while a deadline task can fire at the same instant; and
/// `ScreenCapture.withDeadline(_:_:)` has an abandoned operation and its timer racing the same way.
/// A `CheckedContinuation` resumed twice is a hard crash and one never resumed is a task that hangs
/// forever, so both the pending continuation and the already-delivered value live behind a single
/// lock, and every producer goes through `signal(_:)`, which the lock makes atomic: the first
/// caller wins and every later one is a no-op.
///
/// `OSAllocatedUnfairLock` rather than a `Mutex` or an actor: the critical section is a couple of
/// instructions, it must be callable from a non-async callback (so it cannot `await`), and this runs
/// on every fallback capture and every ScreenCaptureKit attempt.
private final class OneShotSignal<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, Never>?
        var delivered: Value?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Suspends until `signal(_:)` is called, or returns straight away if it already was. Call once.
    func wait() async -> Value {
        await withCheckedContinuation { continuation in
            let alreadyDelivered: Value? = state.withLock { state in
                if let delivered = state.delivered { return delivered }
                state.continuation = continuation
                return nil
            }
            if let alreadyDelivered { continuation.resume(returning: alreadyDelivered) }
        }
    }

    /// Delivers `value` to the waiter. Safe from any thread, and safe to call any number of times —
    /// only the first call has an effect.
    func signal(_ value: Value) {
        let waiting: CheckedContinuation<Value, Never>? = state.withLock { state in
            guard state.delivered == nil else { return nil }
            state.delivered = value
            defer { state.continuation = nil }
            return state.continuation
        }
        waiting?.resume(returning: value)
    }
}
