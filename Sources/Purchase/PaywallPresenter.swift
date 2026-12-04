import AppKit
import SwiftUI

// PAID_SURFACE gate (issue #125): 1.0.0 ships free with no paywall entry point at all, so this
// whole file compiles out. See project.yml's PAID_SURFACE comment for how 2.0 turns it back on.
#if PAID_SURFACE

/// Puts `PaywallView` on screen. **The only way the paywall is ever shown**, from Preferences and
/// from `AccessGate` alike.
///
/// One presentation, in a window of its own, and one at a time app-wide. Both halves of that are
/// deliberate:
///
/// - **A window, not a sheet.** The paywall has to be showable when a locked capture is triggered
///   from the menu bar or a global hotkey, and an accessory app can be in that state with nothing
///   on screen to attach a sheet to. Having a second, sheet-shaped path for the cases where a
///   parent *does* exist would buy nothing and cost the one thing this must not have: two ways to
///   end up with two paywalls (a SwiftUI `.sheet` in Preferences racing an AppKit sheet, say).
/// - **One at a time.** Several editor windows can be open at once, and every one of them shares
///   the same single gate; a second request re-focuses what is already up.
///
/// The window is titled, so `ActivationPolicy` admits it and the app takes a Dock icon for as long
/// as it is showing — the same trade every other ShotSumo window makes.
@MainActor
enum PaywallPresenter {

    private static var window: NSWindow?
    private static var closeObserver: NSObjectProtocol?

    /// Shows the paywall, or re-focuses it if it is already up.
    static func present() {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let controller = NSHostingController(rootView: PaywallView(onDismiss: { dismiss() }))
        // The paywall's height changes with its own state (a loading spinner, a failure sentence, an
        // eligibility-dependent terms paragraph). `.preferredContentSize` is what makes the window
        // track that instead of clipping whatever the first layout happened to be.
        controller.sizingOptions = [.preferredContentSize]

        let newWindow = NSWindow(contentViewController: controller)
        newWindow.styleMask = [.titled, .closable, .fullSizeContentView]
        newWindow.title = "ShotSumo Pro"
        newWindow.titleVisibility = .hidden
        newWindow.titlebarAppearsTransparent = true
        newWindow.isReleasedWhenClosed = false
        newWindow.setContentSize(controller.view.fittingSize)
        newWindow.center()

        window = newWindow
        // Forget it when the user closes it with the red button, so the next request builds a fresh
        // view rather than re-showing a closed window with a stale purchase state.
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: newWindow,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { forget() }
        }

        // The app is an accessory: without forcing activation the window opens behind whatever the
        // user was in, which for the one window that explains why the app just refused to work is
        // not acceptable. Same call, and the same reasoning, as `AppController.openEditor`.
        NSApp.activate(ignoringOtherApps: true)
        newWindow.makeKeyAndOrderFront(nil)
        newWindow.orderFrontRegardless()
    }

    /// Closes the paywall. Safe to call when nothing is showing.
    static func dismiss() {
        window?.close()
        forget()
    }

    private static func forget() {
        window = nil
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            Self.closeObserver = nil
        }
    }
}

#endif
