import AppKit
import os

/// The one place that decides whether ShotSumo is a menu-bar-only accessory or a regular,
/// menu-bar-owning app.
///
/// ShotSumo is `LSUIElement` and spends nearly all of its life as `.accessory`: no Dock icon, no
/// app-switcher entry, no menu bar — just the status item. That is also why the main menu added
/// for issue #155 could not simply be declared and left to show itself: `.accessory` is *defined*
/// as having neither a Dock icon nor a menu bar, and `.regular` is the only policy that grants one.
/// There is no policy that gives a menu bar without a Dock icon, so the Dock icon that appears for
/// as long as a window is open is the accepted cost of having File ▸ Save and Edit ▸ Copy at all.
///
/// The decision is driven by a **count of the app's open windows**, never by "the editor closed".
/// An editor window closing while Preferences is still up must not pull the menu bar out from
/// under Preferences, so nothing here knows or cares which kind of window it is holding.
///
/// Windows are admitted when they *become key*, rather than by scanning `NSApp.windows` on demand.
/// That matters: `NSApp.windows` for a SwiftUI `MenuBarExtra` app also contains framework-owned
/// windows that no user ever sees, and one of those matching a heuristic would pin the app to
/// `.regular` — Dock icon and all — forever. A window the user is working in has necessarily been
/// key at least once.
///
/// `NSObject` only so it can be a target for the selector-based notification observers below —
/// see `start()` for why those are not the block form used elsewhere in this repo.
@MainActor
final class ActivationPolicy: NSObject {
    static let shared = ActivationPolicy()

    /// Weak by construction. A closed editor window is released by `AppController`'s `onClose`
    /// teardown, and a stale entry here must never be the thing that keeps it alive — or that
    /// keeps the Dock icon around after the window is gone.
    private let tracked = NSHashTable<NSWindow>.weakObjects()
    private var isObserving = false

    /// Its own category rather than `capture`: this is app-lifecycle state, and being able to
    /// filter for just the policy flips is the point of logging it at all.
    private static let log = Logger(subsystem: "app.shotsumo", category: "activation")

    private override init() { super.init() }

    /// Starts observing window lifecycle. Safe to call more than once; only the first call binds.
    ///
    /// Selector-based observers rather than the block form used elsewhere in this repo: a block
    /// observer's closure is `@Sendable`, so reaching a non-`Sendable` `Notification` (and the
    /// `NSWindow` inside it) from a main-actor body counts as *sending* it and Swift 6 rejects it.
    /// Objective-C dispatch to a `@MainActor` method has no such crossing. Both notifications are
    /// posted by AppKit on the main thread, so nothing is being smuggled off it either way.
    func start() {
        guard !isObserving else { return }
        isObserving = true
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(windowDidBecomeKeyNotification(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(windowWillCloseNotification(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
    }

    @objc private func windowDidBecomeKeyNotification(_ note: Notification) {
        guard let window = note.object as? NSWindow else { return }
        windowDidBecomeKey(window)
    }

    @objc private func windowWillCloseNotification(_ note: Notification) {
        guard let window = note.object as? NSWindow else { return }
        windowWillClose(window)
    }

    private func windowDidBecomeKey(_ window: NSWindow) {
        guard Self.isAppWindow(window) else { return }
        tracked.add(window)
        refresh()
    }

    private func windowWillClose(_ window: NSWindow) {
        guard tracked.contains(window) else { return }
        tracked.remove(window)
        // `willClose` fires while the window is still on screen and still reports `isVisible`, and
        // AppKit is mid-teardown — demoting from here would race it. Recount on the next main-actor
        // turn instead, once the window is actually down.
        Task { @MainActor in
            self.refresh()
        }
    }

    /// Recomputes the policy from the current window count. Idempotent and cheap — a no-op when the
    /// policy already matches — so it is safe to call from anywhere something might have changed.
    func refresh() {
        // Nothing to install here. The menu bar used to be re-asserted on every pass, because this
        // type built and assigned its own `NSMenu` and SwiftUI kept replacing it; issue #161
        // replaced that with `EditorCommands`, which the framework itself maintains.

        // Re-check visibility rather than trusting membership alone: belt and braces against a
        // window that was ordered out without ever posting `willClose`. A miniaturized window
        // counts — it still lives in the Dock, and taking the Dock icon away from under it would
        // strand it there.
        let open = tracked.allObjects.filter { $0.isVisible || $0.isMiniaturized }.count
        let policy = NSApp.activationPolicy()

        guard open > 0 else {
            guard policy != .accessory else { return }
            // Demote only. Nothing is done to force the menu bar off screen: AppKit drops an
            // accessory app's bar when the app is no longer the active one, and with no window left
            // there is nothing here for the user to go back to. Forcing that along (`NSApp.hide`,
            // activating some other app) would be a focus change the user did not ask for.
            NSApp.setActivationPolicy(.accessory)
            Self.log.debug("activation policy=accessory windows=0")
            return
        }

        guard policy != .regular else { return }
        NSApp.setActivationPolicy(.regular)
        // A policy change on its own does not paint the menu bar — AppKit installs it when the app
        // activates. Nudging an app that is *already* frontmost costs nothing and is not a focus
        // change; forcing activation when it is not would be, so that case is left alone. It
        // resolves itself the moment the user clicks the window, which is when the bar is wanted.
        // (`ignoringOtherApps:` for the same reason `AppController.openEditor(with:)` uses it —
        // see the long note there on why the cooperative `activate()` is not enough for an
        // accessory app, and why this spelling is still the right one on this SDK.)
        if NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        Self.log.debug("activation policy=regular windows=\(open)")
    }

    /// Which windows count as "the app has a window up".
    ///
    ///  - **Titled**: the capture selection overlay is borderless (`SelectionOverlay`), and
    ///    promoting the app mid-capture — Dock icon and menu bar sliding in over the frozen
    ///    screenshot — would be exactly wrong.
    ///  - **Not a sheet**: a sheet is already accounted for by the window it is attached to.
    ///  - **Not the modal window**: an `NSAlert` (the Screen Recording alert in `AppController`)
    ///    is a transient interruption, not a window the user is working in; growing a Dock icon for
    ///    the length of an alert would be pure flicker.
    private static func isAppWindow(_ window: NSWindow) -> Bool {
        window.styleMask.contains(.titled)
            && !window.isSheet
            && NSApp.modalWindow !== window
    }
}
