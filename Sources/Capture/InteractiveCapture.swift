import AppKit
import CoreGraphics
import os
import ScreenCaptureKit

/// The in-app replacement for `screencapture -i` / `-i -w`.
///
/// **Why this exists at all:** `/usr/sbin/screencapture -i` cannot be spawned from an
/// App-Sandboxed process. Since macOS Sierra the spawn trips
/// `deny mach-register com.apple.screencapture.interactive`, and the only entitlement that lifts
/// it fails App Store validation. App Sandbox is mandatory for the Mac App Store, so both
/// interactive modes had to move in-process. Non-interactive `screencapture -m` / `-D` *is*
/// sandbox-legal and stays where it is, in `ScreenCapture`.
///
/// **Freeze-frame, not live overlay.** Every display is captured *first*, then the user selects on
/// the frozen images. The alternative — draw a transparent overlay, hide it, capture, crop — has to
/// win a race against the compositor on every single capture and produces a faint ghost of its own
/// scrim when it loses. Freezing first makes that failure impossible by construction: the overlay
/// is not on screen when the pixels are taken, the desktop cannot change under the selection, and
/// the crop is exact against the very image the user was looking at.
enum InteractiveCapture {

    private static let log = Logger(subsystem: "app.shotsumo", category: "capture")

    /// Windows smaller than this (points, either axis) are dropped from the pick list: they are
    /// almost always off-screen helpers, 1×1 event catchers or shadow proxies, and a candidate the
    /// user cannot see but can accidentally land on is worse than no candidate.
    private static let minimumPickableWindowEdge: CGFloat = 40

    // MARK: - Region

    /// Drag-a-rectangle capture. Returns `.image` on success, `.cancelled` if the user backed out
    /// on purpose, or `.failed` if the pipeline broke somewhere along the way.
    static func region() async -> ScreenCapture.CaptureOutcome {
        let start = DispatchTime.now()
        let frozen: [FrozenScreen]
        switch await freezeAllDisplays(path: "overlay-region") {
        case .frozen(let screens):
            frozen = screens
        case .failed(let reason):
            return .failed(reason)
        }
        let freezeMs = elapsedMs(since: start)
        log.info("capture path=overlay-region stage=freeze displays=\(frozen.count) durationMs=\(freezeMs, format: .fixed(precision: 1))")

        let outcome = await SelectionOverlayController.run(
            mode: .region,
            screens: frozen,
            candidates: [],
            log: log
        )

        switch outcome {
        case .cancelled(let reason):
            log.info("capture path=overlay-region result=cancelled reason=\(reason.rawValue, privacy: .public)")
            return captureOutcome(forCancelReason: reason)

        case .window:
            // Structurally impossible: the overlay was run in `.region` mode. (The associated
            // `intent` is irrelevant here and left unbound — this branch never runs.)
            log.error("capture path=overlay-region result=unexpected-window-outcome")
            return .failed(.regionUnavailable)

        case .region(let displayID, let selection, let intent):
            guard let screen = frozen.first(where: { $0.displayID == displayID }) else {
                log.error("capture path=overlay-region result=display-vanished id=\(displayID, privacy: .public)")
                return .failed(.regionUnavailable)
            }
            guard let crop = CaptureGeometry.cropRect(forSelectionInScreenPoints: selection, on: screen) else {
                log.error("""
                    capture path=overlay-region result=empty-crop id=\(displayID, privacy: .public) \
                    selectionPoints=\(NSStringFromRect(selection), privacy: .public) \
                    scale=\(screen.scale, format: .fixed(precision: 3))
                    """)
                return .failed(.regionUnavailable)
            }
            // `cropping(to:)` shares the parent's data provider rather than copying, so the full
            // frozen frame stays alive as long as the crop does. That is deliberate — it is one
            // reference for the lifetime of an editor window, against a full re-encode of every
            // capture — and it keeps the source's colour space and bit depth exactly as captured,
            // which the exporter's profile/DPI handling depends on.
            guard let image = screen.image.cropping(to: crop) else {
                log.error("capture path=overlay-region result=crop-failed cropPixels=\(NSStringFromRect(crop), privacy: .public)")
                return .failed(.regionUnavailable)
            }
            log.info("""
                capture path=overlay-region result=ok id=\(displayID, privacy: .public) \
                selectionPoints=\(NSStringFromRect(selection), privacy: .public) \
                cropPixels=\(NSStringFromRect(crop), privacy: .public) \
                scale=\(screen.scale, format: .fixed(precision: 3)) \
                image=\(image.width)x\(image.height) \
                durationMs=\(elapsedMs(since: start), format: .fixed(precision: 1))
                """)
            // Remember the rectangle, in the space it was selected in, so it can be shot again
            // without a second drag (issue #199). Only the *selection* is kept — the crop above is
            // re-derived from the live display mode on every repeat, never cached.
            await LastRegionStore.shared.record(
                LastRegion(displayID: displayID, selectionInScreenPoints: selection)
            )
            // `screen.scale` — the frozen display's own measured pixels-per-point — is the scale the
            // crop is in, so it is the scale the editor must render and stamp it at. `intent` is the
            // overlay's own — the only place in the pipeline where it can be anything but `.editor`
            // (issue #324), since every other path here never went through the overlay's commit.
            return .image(ScreenCapture.CapturedImage(image: image, scale: screen.scale), intent: intent)
        }
    }

    // MARK: - Repeat region

    /// Re-capture of an already-known rectangle (issue #199): the region path with the selection
    /// step removed, and nothing else changed.
    ///
    /// Only the one display the region was taken on is frozen — the overlay is what needed every
    /// display, and there is no overlay here. Everything after that is the same code the
    /// interactive path runs: the same `ScreenCapture.captureDisplay(_:)` freeze, the same
    /// `CaptureGeometry.cropRect(forSelectionInScreenPoints:on:)` derivation against the delivered
    /// image, the same `cropping(to:)`. The 0.25 s settle before the freeze is not here because it
    /// belongs to `ScreenCapture.capture(_:)`, which every entry point goes through — and it is
    /// just as load-bearing for a repeat as for a first capture, since a repeat is also reachable
    /// from a menu that has to finish closing before the picture is taken.
    static func repeatRegion(_ region: LastRegion) async -> ScreenCapture.CaptureOutcome {
        let start = DispatchTime.now()

        guard let geometry = await ScreenGeometry.current().first(where: { $0.displayID == region.displayID }) else {
            log.error("capture path=repeat-region result=display-gone id=\(region.displayID, privacy: .public)")
            return .failed(.regionUnavailable)
        }
        guard let selection = region.clampedSelection(toScreenSize: geometry.frame.size) else {
            log.error("""
                capture path=repeat-region result=region-off-screen id=\(region.displayID, privacy: .public) \
                selectionPoints=\(NSStringFromRect(region.selectionInScreenPoints), privacy: .public) \
                screenPoints=\(NSStringFromRect(geometry.frame), privacy: .public)
                """)
            return .failed(.regionUnavailable)
        }
        guard let image = await ScreenCapture.captureDisplay(region.displayID) else {
            // `.displayUnavailable`, not `.noDisplaysAvailable`: exactly one display is ever frozen
            // here — the one the remembered rectangle lives on — so "any display" would be the
            // wrong thing to tell the user (issue #248).
            log.error("capture path=repeat-region result=freeze-failed id=\(region.displayID, privacy: .public)")
            return .failed(.displayUnavailable)
        }

        let screen = FrozenScreen(geometry: geometry, image: image)
        guard let crop = CaptureGeometry.cropRect(forSelectionInScreenPoints: selection, on: screen) else {
            log.error("""
                capture path=repeat-region result=empty-crop id=\(region.displayID, privacy: .public) \
                selectionPoints=\(NSStringFromRect(selection), privacy: .public) \
                scale=\(screen.scale, format: .fixed(precision: 3))
                """)
            return .failed(.regionUnavailable)
        }
        guard let cropped = screen.image.cropping(to: crop) else {
            log.error("capture path=repeat-region result=crop-failed cropPixels=\(NSStringFromRect(crop), privacy: .public)")
            return .failed(.regionUnavailable)
        }
        log.info("""
            capture path=repeat-region result=ok id=\(region.displayID, privacy: .public) \
            selectionPoints=\(NSStringFromRect(selection), privacy: .public) \
            cropPixels=\(NSStringFromRect(crop), privacy: .public) \
            scale=\(screen.scale, format: .fixed(precision: 3)) \
            image=\(cropped.width)x\(cropped.height) \
            durationMs=\(elapsedMs(since: start), format: .fixed(precision: 1))
            """)
        // No overlay ran for a repeat capture — there was no selection step to carry an intent out
        // of — so this is always `.editor`, same as every non-region path.
        return .image(ScreenCapture.CapturedImage(image: cropped, scale: screen.scale), intent: .editor)
    }

    // MARK: - Window

    /// Click-a-window capture. The backdrop is the same frozen overlay; the *result* is not cropped
    /// out of it but captured from the chosen window in isolation, which is materially better than
    /// a crop — an isolated capture has no windows occluding it and gets the window's real bounds.
    /// It is also the closest match to the old `-i -w -o`, which omitted the window shadow.
    static func window() async -> ScreenCapture.CaptureOutcome {
        let start = DispatchTime.now()

        // Freeze and enumerate concurrently: both are round trips to the window server and neither
        // depends on the other. The list is gathered *before* the overlay exists, so ShotSumo's own
        // overlay windows cannot appear in it — and the `windowLayer == 0` filter in
        // `pickableWindows()` would exclude them regardless.
        async let frozenTask = freezeAllDisplays(path: "overlay-window")
        async let candidatesTask = pickableWindows()
        let frozenResult = await frozenTask
        let candidates = await candidatesTask

        let frozen: [FrozenScreen]
        switch frozenResult {
        case .frozen(let screens):
            frozen = screens
        case .failed(let reason):
            return .failed(reason)
        }
        // No candidates means `SCShareableContent` failed, timed out, or genuinely found nothing —
        // and the overlay has nothing to offer in any of those cases (issue #248). Running it
        // anyway shows the user a frozen desktop where no window ever highlights and every click
        // reports "nothing under the cursor", which reads as the feature being broken rather than
        // as the capture having failed. Fail here instead, before anything is put on screen.
        guard !candidates.isEmpty else {
            log.error("capture path=overlay-window result=no-windows")
            return .failed(.noWindowsAvailable)
        }
        log.info("""
            capture path=overlay-window stage=freeze displays=\(frozen.count) \
            candidates=\(candidates.count) durationMs=\(elapsedMs(since: start), format: .fixed(precision: 1))
            """)

        let outcome = await SelectionOverlayController.run(
            mode: .window,
            screens: frozen,
            candidates: candidates,
            log: log
        )

        switch outcome {
        case .cancelled(let reason):
            log.info("capture path=overlay-window result=cancelled reason=\(reason.rawValue, privacy: .public)")
            return captureOutcome(forCancelReason: reason)

        case .region:
            log.error("capture path=overlay-window result=unexpected-region-outcome")
            return .failed(.windowUnavailable)

        case .window(let pick, let intent):
            // The overlay windows have been ordered out and closed by the time `run` returns, but
            // ordering out is a request to the window server, not a synchronous repaint. Give it a
            // beat so the isolated capture below cannot possibly race it. (With
            // `desktopIndependentWindow` the overlay is not in the captured content anyway; this
            // only guards the fallback, which does read the frozen frame.)
            try? await Task.sleep(for: .milliseconds(100))

            if let captured = await captureIsolatedWindow(pick) {
                // `app=` is deliberately *not* `privacy: .public`: which application the user
                // screenshotted is the one genuinely sensitive thing this pipeline knows, and a
                // public interpolation writes it in clear text into a system-wide log that any
                // sysdiagnose carries off the machine. The window id and the geometry stay public —
                // they are what a bug report needs and they name nothing.
                log.info("""
                    capture path=overlay-window result=ok source=sck wid=\(pick.windowID, privacy: .public) \
                    app=\(pick.appName) \
                    framePoints=\(NSStringFromRect(pick.frame), privacy: .public) \
                    image=\(captured.image.width)x\(captured.image.height) \
                    scale=\(captured.scale, format: .fixed(precision: 3)) \
                    durationMs=\(elapsedMs(since: start), format: .fixed(precision: 1))
                    """)
                // `intent` is the overlay's own — ⌘C/⌘S on window-pick (issue #342) now reaches
                // here exactly as region's ⌘C/⌘S already does in `region()` above — the only place
                // in this pipeline where a window-pick capture can be anything but `.editor`.
                return .image(captured, intent: intent)
            }

            // Degrade to cropping the frozen frame rather than failing outright: the user has
            // already committed to a window and a slightly occluded picture beats nothing.
            guard let captured = cropFrozenFrame(to: pick, in: frozen) else {
                log.error("capture path=overlay-window result=failed wid=\(pick.windowID, privacy: .public)")
                return .failed(.windowUnavailable)
            }
            log.notice("""
                capture path=overlay-window result=ok source=frozen-crop-fallback \
                wid=\(pick.windowID, privacy: .public) image=\(captured.image.width)x\(captured.image.height) \
                scale=\(captured.scale, format: .fixed(precision: 3)) \
                durationMs=\(elapsedMs(since: start), format: .fixed(precision: 1))
                """)
            return .image(captured, intent: intent)
        }
    }

    // MARK: - Cancel-reason mapping

    /// Maps the overlay's cancel reason to a capture outcome. Every reason but `.noDisplays` names
    /// a deliberate user action — Esc, right-click, a click that never cleared the drag threshold,
    /// or a window-pick click with nothing under the cursor — so those stay `.cancelled` and
    /// silent. `.noDisplays` is different in kind: it means `SelectionOverlayController` was asked
    /// to run over zero frozen displays, which is the freeze pipeline failing, not something the
    /// user chose. `region()`/`window()` already guard against reaching the overlay that way, so
    /// this branch is defensive rather than reachable today — but it is exactly the case #159
    /// exists to catch, so it is treated as a failure here rather than folded into `.cancelled`.
    /// Not `private` so the mapping can be exercised directly from `ShotSumoUnitTests`.
    static func captureOutcome(forCancelReason reason: CaptureCancelReason) -> ScreenCapture.CaptureOutcome {
        switch reason {
        case .noDisplays:
            return .failed(.noDisplaysAvailable)
        case .escape, .rightClick, .clickWithoutDrag, .noWindowUnderCursor:
            return .cancelled
        }
    }

    // MARK: - Freezing

    /// Captures every attached display, concurrently, and pairs each image with its geometry — or
    /// the reason the caller should report instead.
    ///
    /// Concurrent because the displays are independent and a 5K panel takes long enough that doing
    /// two in series is perceptible at the front of an interaction the user is waiting on. Results
    /// come back in completion order, so they are re-sorted by display id to keep logs stable.
    ///
    /// **All or nothing** (issue #248). A short freeze used to be passed to the overlay as-is, which
    /// covered the displays that froze and left the ones that did not showing a live desktop under
    /// no scrim — a selection made there is cropped out of an image that was never taken, and
    /// nothing downstream can tell the difference. There is nothing to salvage from a half-frozen
    /// screen, so the capture is refused before the overlay is shown.
    ///
    /// `path` is the caller's own log vocabulary (`overlay-region` / `overlay-window`), so a failing
    /// freeze is logged under the same path as the rest of that capture.
    private static func freezeAllDisplays(path: String) async -> FreezeResult {
        let geometries = await ScreenGeometry.current()

        let frozen: [FrozenScreen] = await withTaskGroup(of: FrozenScreen?.self) { group in
            for geometry in geometries {
                group.addTask {
                    guard let image = await ScreenCapture.captureDisplay(geometry.displayID) else {
                        return nil
                    }
                    return FrozenScreen(geometry: geometry, image: image)
                }
            }
            var frozen: [FrozenScreen] = []
            for await result in group {
                if let result { frozen.append(result) }
            }
            return frozen.sorted { $0.displayID < $1.displayID }
        }

        guard let reason = failureReason(forFrozen: frozen.count, of: geometries.count) else {
            return .frozen(frozen)
        }
        log.error("""
            capture path=\(path, privacy: .public) \
            result=\(frozen.isEmpty ? "no-displays" : "partial-freeze", privacy: .public) \
            frozen=\(frozen.count, privacy: .public) of=\(geometries.count, privacy: .public)
            """)
        return .failed(reason)
    }

    /// What one attempt to freeze every attached display came to. Not `Result`, whose `Failure` has
    /// to be an `Error`: `CaptureFailureReason` is a description for the user, not something thrown.
    private enum FreezeResult: Sendable {
        /// Every attached display came back, sorted by display id.
        case frozen([FrozenScreen])
        /// Nothing at all froze, or only some displays did — either way the capture stops here.
        case failed(ScreenCapture.CaptureFailureReason)
    }

    /// The failure a freeze tally amounts to, or `nil` when every attached display came back.
    ///
    /// Not `private` so `ShotSumoUnitTests` can assert the rule without a window server. The middle
    /// case is the one worth pinning down: *some* displays frozen used to count as success
    /// (issue #248), it cannot be reproduced on a single-display machine, and getting it wrong is
    /// invisible until someone selects over the display that failed.
    static func failureReason(forFrozen frozen: Int, of total: Int) -> ScreenCapture.CaptureFailureReason? {
        if total > 0, frozen == total { return nil }
        return frozen == 0 ? .noDisplaysAvailable : .displayUnavailable
    }

    // MARK: - Window enumeration

    /// Pickable on-screen windows, **front-to-back**, with frames converted to AppKit global points.
    ///
    /// `SCShareableContent.windows` has no documented ordering, so the z-order comes from
    /// `CGWindowListCopyWindowInfo(.optionOnScreenOnly, …)`, which *is* documented as front-to-back.
    /// Windows absent from that list sort last. Only `windowLayer == 0` survives — that is the
    /// normal application-window layer, so the menu bar, the Dock, status items and (were it ever
    /// present) our own `.screenSaver`-level overlay are all excluded without naming them.
    private static func pickableWindows() async -> [PickableWindow] {
        let zOrder = frontToBackWindowOrder()
        let menuBarHeight = CGDisplayBounds(CGMainDisplayID()).height

        do {
            // Bounded like every other ScreenCaptureKit await (issue #245): this one runs while the
            // user is waiting on an overlay that has not appeared yet, so a wedged window server
            // here is a capture that never starts and a hotkey that stays dead for the session.
            // The whole enumeration lives inside the closure because `SCShareableContent` is not
            // `Sendable` and cannot cross it — only the finished candidate list comes back out.
            return try await ScreenCapture.withDeadline(ScreenCapture.sckTimeout) { () async throws -> [PickableWindow] in
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                return windowCandidates(in: content, zOrder: zOrder, menuBarHeightInPoints: menuBarHeight)
            }
        } catch is ScreenCapture.TimeoutError {
            log.error("""
                capture path=sck mode=window-list result=timeout \
                timeoutSeconds=\(ScreenCapture.sckTimeout.components.seconds, privacy: .public)
                """)
            return []
        } catch {
            log.error("overlay: SCShareableContent failed: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    /// The filtering, conversion and z-ordering half of `pickableWindows()`, split out only so the
    /// non-`Sendable` `SCShareableContent` never has to leave the deadline's closure.
    private static func windowCandidates(
        in content: SCShareableContent,
        zOrder: [CGWindowID: Int],
        menuBarHeightInPoints: CGFloat
    ) -> [PickableWindow] {
        let candidates = content.windows.compactMap { window -> PickableWindow? in
            guard window.windowLayer == 0, window.isOnScreen else { return nil }
            let frame = window.frame
            // `SCWindow.frame` describes another process's window and is not ours to trust: a window
            // being torn down mid-enumeration can report a degenerate frame, and an infinite or NaN
            // edge would then travel through `appKitGlobalRect` into the overlay's hit-testing and
            // into the `Int(_:)` conversions that size the isolated capture — where a non-finite
            // value is a trap, not a wrong number. Rejected here, once, at the boundary.
            // (The size floor below already rejects NaN, since every NaN comparison is false, but
            // it happily admits `.infinity`.)
            guard frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite else {
                return nil
            }
            guard frame.width >= minimumPickableWindowEdge, frame.height >= minimumPickableWindowEdge else {
                return nil
            }
            return PickableWindow(
                windowID: window.windowID,
                frame: CaptureGeometry.appKitGlobalRect(
                    fromCoreGraphicsGlobal: frame,
                    menuBarDisplayHeightInPoints: menuBarHeightInPoints
                ),
                appName: window.owningApplication?.applicationName ?? "Unknown",
                title: window.title
            )
        }

        return candidates.sorted { a, b in
            (zOrder[a.windowID] ?? Int.max) < (zOrder[b.windowID] ?? Int.max)
        }
    }

    /// `windowID → front-to-back index`. Needs no extra permission: only ids are read, not titles
    /// or images.
    private static func frontToBackWindowOrder() -> [CGWindowID: Int] {
        guard let info = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return [:]
        }
        var order: [CGWindowID: Int] = [:]
        for (index, entry) in info.enumerated() {
            guard let id = entry[kCGWindowNumber as String] as? CGWindowID else { continue }
            order[id] = index
        }
        return order
    }

    // MARK: - Isolated window capture

    /// Captures one window on its own via `SCContentFilter(desktopIndependentWindow:)`.
    /// Returns `nil` on any failure so the caller can fall back to the frozen frame.
    private static func captureIsolatedWindow(_ pick: PickableWindow) async -> ScreenCapture.CapturedImage? {
        do {
            // One deadline over the whole SCK sequence (issue #245) — the same shape, and for the
            // same reasons, as `ScreenCapture.captureViaSCK`: none of `SCShareableContent`,
            // `SCWindow`, `SCContentFilter` or `SCStreamConfiguration` is `Sendable`, so the
            // sequence cannot be split across closures, and it is the total wait that matters.
            return try await ScreenCapture.withDeadline(ScreenCapture.sckTimeout) { () async throws -> ScreenCapture.CapturedImage? in
                // Re-resolve the `SCWindow` from a fresh snapshot: `SCWindow` is a non-`Sendable` class
                // and could not have been carried across the overlay's main-actor hop, and a fresh
                // snapshot is what we want anyway now that the overlay is gone.
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                guard let window = content.windows.first(where: { $0.windowID == pick.windowID }) else {
                    log.notice("overlay: window \(pick.windowID, privacy: .public) vanished before capture")
                    return nil
                }

                let filter = SCContentFilter(desktopIndependentWindow: window)

                let config = SCStreamConfiguration()
                // `contentRect` is in points and `pointPixelScale` is the filter's own pixels-per-point,
                // so this asks for the window at its native resolution on whichever display it is on —
                // without the caller having to work out which display that is.
                //
                // Both numbers come out of ScreenCaptureKit describing another process's window, so
                // they go through `CaptureGeometry.pixelLength` rather than straight into `Int(_:)`:
                // that conversion *traps* on a non-finite double, and a window in a bad state (or a
                // `pointPixelScale` of zero on a display being reconfigured) would take the whole app
                // down mid-capture. Refusing the window instead drops us onto the frozen-frame crop
                // fallback the caller already has, which is exactly the right outcome.
                let scale = CGFloat(filter.pointPixelScale)
                guard let pixelWidth = CaptureGeometry.pixelLength(filter.contentRect.width * scale),
                      let pixelHeight = CaptureGeometry.pixelLength(filter.contentRect.height * scale),
                      scale.isFinite, scale > 0
                else {
                    log.notice("""
                        overlay: window \(pick.windowID, privacy: .public) reported an unusable size \
                        contentRect=\(NSStringFromRect(filter.contentRect), privacy: .public) \
                        pointPixelScale=\(filter.pointPixelScale, privacy: .public) \
                        — falling back to the frozen frame
                        """)
                    return nil
                }
                config.width = max(pixelWidth, 1)
                config.height = max(pixelHeight, 1)
                config.showsCursor = false
                config.captureResolution = .best
                // Matches the old `screencapture -i -w -o`, which omitted the window shadow.
                config.ignoreShadowsSingleWindow = true
                config.includeChildWindows = true
                // Same reasoning as `ScreenCapture.captureViaSCK`: embed the capturing display's own
                // profile rather than assuming a wide-gamut panel.
                if let displayID = displayID(containing: pick.frame),
                   let colorSpaceName = CGDisplayCopyColorSpace(displayID).name {
                    config.colorSpaceName = colorSpaceName
                }

                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                // `pointPixelScale` is the filter's own pixels-per-point — the scale the image above was
                // asked for and therefore the scale it is in — so it is what the editor must size and
                // stamp at, whichever display the window happened to be on.
                return ScreenCapture.CapturedImage(image: image, scale: scale)
            }
        } catch is ScreenCapture.TimeoutError {
            log.error("""
                capture path=sck mode=window wid=\(pick.windowID, privacy: .public) result=timeout \
                timeoutSeconds=\(ScreenCapture.sckTimeout.components.seconds, privacy: .public) \
                — falling back to the frozen frame
                """)
            return nil
        } catch {
            log.notice("""
                overlay: isolated window capture failed: \
                \(error.localizedDescription, privacy: .public) — falling back to the frozen frame
                """)
            return nil
        }
    }

    /// Last-resort window capture: crop the picked window's rect out of the frozen frame of
    /// whichever display holds its centre.
    private static func cropFrozenFrame(to pick: PickableWindow, in frozen: [FrozenScreen]) -> ScreenCapture.CapturedImage? {
        let centre = CGPoint(x: pick.frame.midX, y: pick.frame.midY)
        guard let screen = frozen.first(where: { $0.frame.contains(centre) }) else { return nil }
        let local = CaptureGeometry
            .screenLocalRect(fromAppKitGlobal: pick.frame, screenFrame: screen.frame)
            .intersection(CGRect(origin: .zero, size: screen.frame.size))
        guard !local.isNull, !local.isEmpty,
              let crop = CaptureGeometry.cropRect(forSelectionInScreenPoints: local, on: screen),
              let image = screen.image.cropping(to: crop)
        else { return nil }
        // Cropped out of that display's frozen frame, so it is in that display's scale — not the
        // isolated capture's `pointPixelScale`, which this path never ran.
        return ScreenCapture.CapturedImage(image: image, scale: screen.scale)
    }

    /// `CGDirectDisplayID` of the display containing `rect`'s centre, in AppKit global points.
    /// `CGGetDisplaysWithPoint` wants CoreGraphics coordinates, so this goes through `NSScreen`'s
    /// AppKit-space frames instead — but off the main actor, which `NSScreen` forbids. Hence the
    /// comparison against `CGDisplayBounds`, converted into AppKit space by the same pure helper
    /// the rest of this file uses.
    private static func displayID(containing rect: CGRect) -> CGDirectDisplayID? {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &displays, &count)

        let menuBarHeight = CGDisplayBounds(CGMainDisplayID()).height
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        return displays.first { id in
            CaptureGeometry.appKitGlobalRect(
                fromCoreGraphicsGlobal: CGDisplayBounds(id),
                menuBarDisplayHeightInPoints: menuBarHeight
            ).contains(centre)
        }
    }

    // MARK: - Telemetry

    private static func elapsedMs(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }
}
