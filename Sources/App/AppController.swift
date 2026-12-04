import AppKit
import os

/// Coordinates the capture → editor flow. Single entry point (`capture()`) shared by both the
/// menu item and the global hotkey, guarded so a second trigger during an in-progress capture
/// is ignored.
@MainActor
final class AppController {
    static let shared = AppController()

    private var isCapturing = false
    private var editors: [EditorWindowController] = []

    /// Same subsystem/category as `ScreenCapture`'s logger — the permission-denied path below is
    /// conceptually part of the capture pipeline, just not something `ScreenCapture` itself can
    /// log since the decision (alert or not) lives here.
    private static let log = Logger(subsystem: "app.shotsumo", category: "capture")

    /// UserDefaults key tracking whether we've already fired the system Screen Recording prompt
    /// at least once, so we know whether to *also* show our own alert (issue #25 — never show
    /// both at once) on top of the system request that `capture()` now issues on every denial.
    private static let hasRequestedScreenRecordingKey = "hasRequestedScreenRecording"

    private init() {}

    /// Runs the native selector for the given mode; on success acts on the capture's
    /// `CaptureIntent` — opens an editor window (what every mode does by default), or, for a region
    /// or window-pick capture committed with ⌘C/⌘S (issues #324, #342), finishes straight to the
    /// clipboard or the output folder with no editor at all. Cancelling (Esc, right-click, a click
    /// without a drag, …) aborts silently — no window, no error dialog. A genuine pipeline failure
    /// is a different outcome (issue #159) and surfaces `presentCaptureFailureAlert(_:)` instead.
    /// Defaults to `.region` so the global hotkey (which only knows about a single `capture()`
    /// entry point) keeps working.
    func capture(_ mode: ScreenCapture.CaptureMode = .region) {
        guard !isCapturing else { return }

        // The capture gate is gone for good (issue #344 — freemium split). ShotSumo is free to
        // install and use; the subscription buys specific editor tools and formats, checked by
        // `EditorAccess` at the point each of those is used, not here. Capture itself is never
        // gated, in any mode — see `Sources/Capture/`'s own prohibition on the same thing.

        guard ScreenCapture.hasScreenRecordingPermission else {
            // Issue #144: this sticky flag used to gate the system request itself, so once it
            // was set the app would never call `requestScreenRecordingPermission()` again. But
            // the flag lives in UserDefaults, which outlives the TCC row it's tracking —
            // Migration Assistant, restore from backup, reinstall, `tccutil reset
            // ScreenCapture`, and even a `DEVELOPMENT_TEAM` change can all clear the row while
            // leaving the flag set. Result: flag = true + row gone = System Settings has no row
            // to grant, and the app can never ask again — recoverable only from a terminal
            // (`defaults write app.shotsumo hasRequestedScreenRecording -bool NO`).
            //
            // So the system request now always fires here: it's idempotent (a silent no-op once
            // macOS already has a decision on file) and it's the only thing that
            // (re-)registers ShotSumo in the Screen Recording pane. The flag still exists, but
            // only to decide whether we *also* show our own alert — never show the system TCC
            // prompt and the custom alert at once (issue #25), so the very first-ever ask stays
            // silent and every later denied capture layers the alert on top.
            let isFirstAsk = !UserDefaults.standard.bool(forKey: Self.hasRequestedScreenRecordingKey)
            UserDefaults.standard.set(true, forKey: Self.hasRequestedScreenRecordingKey)

            let granted = ScreenCapture.requestScreenRecordingPermission()
            Self.log.notice("capture path=permission-denied firstAsk=\(isFirstAsk) requestGranted=\(granted)")

            if !isFirstAsk {
                Self.presentPermissionAlert()
            }
            return
        }

        isCapturing = true

        // Capture suspends while the user makes a selection, so the app stays responsive without
        // any thread juggling. This `Task` inherits `@MainActor`, so the code after the `await`
        // is already back on the main actor and can touch UI directly.
        Task { [weak self] in
            // Cleared in two places on purpose, and both are load-bearing. `isCapturing` is the
            // guard every capture entry point passes through, so a path that leaves it set does not
            // lose one screenshot — it silently disables the hotkey, the menu item and the repeat
            // action for the rest of the session, with nothing on screen to explain why.
            //
            //  * The `defer` is the backstop: tying the reset to this closure's exit means no future
            //    early return can reintroduce that.
            //  * The explicit assignment below is what actually clears the flag in time, because the
            //    `defer` alone is too late. `.failed` ends in `presentCaptureFailureAlert`, whose
            //    `runModal()` spins a nested run loop for as long as the alert is on screen, and
            //    Carbon hotkeys are still delivered during it — so with the reset deferred, a hotkey
            //    pressed while the alert is up would hit `guard !isCapturing` and be swallowed.
            defer { self?.isCapturing = false }

            let outcome = await ScreenCapture.capture(mode)   // hops off the main actor for the work
            self?.isCapturing = false
            switch outcome {
            case .image(let captured, let intent):
                switch intent {
                case .editor:
                    // The scale comes from the pipeline rather than being re-derived from
                    // whichever display the cursor is on — see `ScreenCapture.CapturedImage`.
                    self?.openEditor(with: captured.image, scale: captured.scale)
                case .copy:
                    await Self.finishCopy(captured)
                case .save:
                    await Self.finishSave(captured)
                }
            case .cancelled:
                break // the user backed out on purpose — stay completely silent
            case .failed(let reason):
                Self.presentCaptureFailureAlert(reason)
            }
        }
    }

    /// Re-captures the region the last region capture used, if there still is one (issue #199).
    ///
    /// Resolving the rectangle here rather than inside `ScreenCapture` is what keeps the capture
    /// pipeline free of app state: `LastRegionStore` is main-actor, this method already is, and
    /// what crosses over is a plain `Sendable` value. Silent when nothing is remembered or the
    /// display it was taken on is gone — both entry points are already disabled in that state, so
    /// reaching here means a hotkey fired between a display disappearing and the menu noticing,
    /// which is a non-event rather than something to interrupt the user about.
    func captureLastRegion() {
        guard let region = LastRegionStore.shared.usableRegion else {
            Self.log.notice("capture path=repeat-region result=unavailable")
            return
        }
        capture(.repeatRegion(region))
    }

    /// Frontmost (most recently opened) editor, if any. Used by the UITest menu bridge.
    var frontEditor: EditorWindowController? { editors.last }

    /// Opens an editor window for `image`. Shared by the real capture success path and the
    /// `--uitest-editor` launch-argument hook (see `AppDelegate`) so UI tests never need to
    /// drive interactive `screencapture` or the Screen Recording TCC prompt.
    ///
    /// `scale` is the source display's pixels per point, as reported by the capture pipeline
    /// (`ScreenCapture.CapturedImage`). It defaults to `unknownScale` for the fixture path, which
    /// loads a PNG off disk and so has no source display at all — the editor then falls back to
    /// resolving a screen itself.
    func openEditor(with image: CGImage, scale: CGFloat = ScreenCapture.CapturedImage.unknownScale) {
        let controller = EditorWindowController(image: image, scale: scale)
        controller.onClose = { [weak self, weak controller] in
            self?.editors.removeAll { $0 === controller }
        }
        editors.append(controller)

        // ShotSumo is an LSUIElement/accessory app. Right after a `screencapture` invocation the
        // previously-frontmost app is still active, and the cooperative `NSApp.activate()`
        // (macOS 14+) is a *request* the system is free to deny in that situation — the editor
        // window then opens behind it. `NSApp.activate(ignoringOtherApps:)` only carries a soft
        // "will be deprecated in a future release" notice on this SDK (macOS 26) — no warning,
        // still fully functional — so it's used here. The alternative,
        // `NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps])`, is
        // worse, not better: the SDK header marks `.activateIgnoringOtherApps` itself as
        // "deprecated in macOS 14 and will have no effect", i.e. that route would silently stop
        // forcing activation. Verified against
        // AppKit.framework/Versions/C/Headers/{NSApplication,NSRunningApplication}.h.
        NSApp.activate(ignoringOtherApps: true)

        // `EditorWindowController.init` already resolves the screen under the mouse cursor (the
        // one the user just captured on) and centers on it directly — no re-centering needed here.
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.orderFrontRegardless()
    }

    // MARK: - ⌘C / ⌘S: finish without an editor (issue #324)

    /// The ⌘C path: copy straight to the pasteboard and confirm with a toast, no editor window.
    ///
    /// Deliberately does not call `NSApp.activate` anywhere in this path — the point of the
    /// shortcut is that focus stays with whatever app was frontmost before the capture, and
    /// `SelectionOverlayController.dismiss(outcome:)` is what hands it back for exactly that
    /// reason (mirroring what it already does on a cancel).
    private static func finishCopy(_ captured: ScreenCapture.CapturedImage) async {
        if await Exporter.copyToPasteboard(captured.image, scale: captured.scale) {
            CaptureToast.show("Copied to clipboard", success: true)
        } else {
            CaptureToast.show("Copy failed", success: false)
        }
    }

    /// The ⌘S path: resolve (and, if necessary, ask for) an output folder, write into it off the
    /// main actor, then reveal it in Finder exactly as `EditorWindowController`'s own save branch
    /// does. A `nil` folder means the user cancelled the chooser — write nothing, show nothing,
    /// stay silent, the same as any other capture the user backed out of.
    private static func finishSave(_ captured: ScreenCapture.CapturedImage) async {
        guard let folder = resolvedOutputFolderForDirectSave() else { return }
        guard let url = await write(captured.image, scale: captured.scale, to: folder) else {
            CaptureToast.show("Save failed", success: false)
            return
        }
        if SettingsStore.revealInFinderAfterSave {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        CaptureToast.show("Saved \(url.path)", success: true)
    }

    /// Mirrors `EditorWindowController.export(_:)` → `promptForOutputFolderThenSave()`, but
    /// synchronously and with no window to hang a sheet on — `OutputFolderPicker.presentModally`
    /// is the sheet-less half of that same type, built for exactly this kind of caller.
    private static func resolvedOutputFolderForDirectSave() -> SettingsStore.OutputFolder? {
        if case .resolved(let folder) = SettingsStore.resolvedOutputFolder {
            return folder
        }

        // Captured *before* activation, same shape as `SelectionOverlayController.previousApp` —
        // and restored below on both exits, pick or cancel. That restore is only needed on this
        // path: a ⌘C, and a ⌘S with a folder already configured (the early return above), never
        // call `NSApp.activate` at all, so there is nothing for either of them to undo. Only the
        // first-time chooser forces activation, so only it has to hand focus back afterwards.
        let previousApp = NSWorkspace.shared.frontmostApplication

        // Same constraint `presentPermissionAlert()` is under: ShotSumo is an accessory app, the
        // overlay has already handed focus back to whatever was frontmost before the capture, and
        // without forcing activation first the folder panel would open behind that app instead of
        // in front of it.
        NSApp.activate(ignoringOtherApps: true)

        let reason: OutputFolderPicker.Reason
        if case .unavailable = SettingsStore.resolvedOutputFolder {
            reason = .unavailable
        } else {
            reason = .neverChosen
        }
        guard let url = OutputFolderPicker.presentModally(reason: reason) else {
            // Cancel path: restore before returning `nil` — `finishSave` writes nothing and shows
            // nothing from here, so there is no later point that could do this instead.
            previousApp?.activate()
            return nil
        }
        // Restore now, before the write: encoding and writing the PNG is not UI and does not care
        // which app is frontmost, and `SettingsStore.revealInFinderAfterSave` (in `finishSave`,
        // after this returns) is a *second*, deliberate activation of Finder that has to land
        // after this one to be the one the user sees.
        previousApp?.activate()

        SettingsStore.outputFolder = url
        // Re-resolve rather than hand-building an `OutputFolder`, same reason
        // `promptForOutputFolderThenSave()` does: `needsSecurityScope` is `fileprivate` to
        // `SettingsStore` on purpose, so this is the only sound way to get a bookmark-backed one.
        if case .resolved(let resolved) = SettingsStore.resolvedOutputFolder {
            return resolved
        }
        // The setter can swallow a `bookmarkData` failure, so re-resolution can come back empty
        // for a folder just picked half a second ago. The panel's grant is live for this process
        // regardless, so the save still goes ahead against the picked URL — only the *memory* of
        // the choice is lost, and the next save asks again. A ⌘S that produced a chooser, a
        // folder, and then no file is the one outcome this must never have.
        Self.log.notice("save folder could not be remembered; saving into the picked folder for this run only")
        return SettingsStore.transientOutputFolder(url)
    }

    /// The expensive half, off the main actor — same shape as
    /// `EditorWindowController.runExport`'s `.save` branch: encoding and writing are real work,
    /// and `AppController`'s job stops at deciding to do them.
    private nonisolated static func write(
        _ image: CGImage,
        scale: CGFloat,
        to folder: SettingsStore.OutputFolder
    ) async -> URL? {
        // Security-scoped access (when the folder came from a bookmark) is bracketed for exactly
        // this write — see `SettingsStore.OutputFolder.withAccess`.
        folder.withAccess { Exporter.save(image, to: $0, scale: scale) }
    }

    /// Explains why capture didn't run and offers a shortcut to the Screen Recording settings
    /// pane. macOS only applies a freshly-granted permission after the app relaunches, so we
    /// can't just retry the capture — the user has to quit and reopen ShotSumo. ShotSumo is an
    /// `LSUIElement` accessory app with no Dock icon and no window to close, so "quit and
    /// reopen" isn't otherwise reachable from the UI — hence the third button.
    private static func presentPermissionAlert() {
        // Same accessory-app activation constraint as `openEditor(with:)` above: force activation
        // so the modal alert doesn't present behind whichever app was frontmost during capture.
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Screen Recording permission needed"
        alert.informativeText = "ShotSumo needs Screen Recording permission to capture your screen. Grant it in System Settings › Privacy & Security › Screen & System Audio Recording, then quit and reopen ShotSumo — macOS only applies the permission after a restart. ShotSumo has no Dock icon or window to quit from, so use \"Quit ShotSumo\" below when you're ready to restart it."

        // Button order and NSAlert's key-equivalent rules (verified against this SDK's
        // NSAlert.h, `addButtonWithTitle:` doc comment): the *first* button added always gets
        // Return, regardless of its title, and *any* button titled exactly "Cancel" gets Escape,
        // regardless of the order it was added in — the binding is title-based, not
        // position-based. So "Open System Settings" first makes it the non-destructive default
        // (Return / `.alertFirstButtonReturn`); "Cancel" second still gets Escape from its title
        // alone; "Quit ShotSumo" last is destructive, gets no automatic key equivalent, and maps
        // to `.alertThirdButtonReturn` — nothing destructive triggers on a stray Return or Esc.
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit ShotSumo")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        case .alertThirdButtonReturn:
            NSApp.terminate(nil)
        default:
            break // Cancel (.alertSecondButtonReturn) — no action.
        }
    }

    /// Tells the user a capture genuinely broke (issue #159) — as opposed to `.cancelled`, which
    /// stays silent because the user chose it. Every reason already has a matching `log.error`
    /// back in the capture pipeline; this is the one place that turns one of them into something
    /// on screen, so the message per reason is concrete rather than one generic string. Mirrors
    /// `presentPermissionAlert()`'s presentation: same forced activation, same modal alert — just
    /// a single acknowledgement button, since there is nothing else useful to offer here.
    private static func presentCaptureFailureAlert(_ reason: ScreenCapture.CaptureFailureReason) {
        NSApp.activate(ignoringOtherApps: true)

        let (message, info): (String, String)
        switch reason {
        case .noDisplaysAvailable:
            message = "Couldn't capture the screen"
            info = "ShotSumo couldn't take a picture of any display. If this keeps happening, check that ShotSumo is still enabled in System Settings › Privacy & Security › Screen & System Audio Recording — a signing or system change can silently revoke that grant."
        case .displayUnavailable:
            message = "Couldn't capture that display"
            info = "ShotSumo couldn't take a picture of one of your displays, so it stopped rather than work from a screen that was only half frozen. Please try the capture again — if it keeps happening, check that ShotSumo is still enabled in System Settings › Privacy & Security › Screen & System Audio Recording."
        case .noWindowsAvailable:
            message = "Couldn't find a window to capture"
            info = "ShotSumo didn't find any window it could capture. Try again once the window you want is open and in front — if it keeps happening, check that ShotSumo is still enabled in System Settings › Privacy & Security › Screen & System Audio Recording."
        case .regionUnavailable:
            message = "Couldn't capture that selection"
            info = "ShotSumo froze the screen but couldn't turn your selection into an image. Please try the capture again."
        case .windowUnavailable:
            message = "Couldn't capture that window"
            info = "ShotSumo couldn't capture the window you picked, even as a screen crop. It may have closed or moved — please try again."
        case .screenUnavailable:
            message = "Couldn't capture the screen"
            info = "ShotSumo couldn't take a picture of the screen. If this keeps happening, check that ShotSumo is still enabled in System Settings › Privacy & Security › Screen & System Audio Recording — a signing or system change can silently revoke that grant."
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = info
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
