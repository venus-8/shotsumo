import AppKit
import CoreGraphics
import SwiftUI
import KeyboardShortcuts

/// SwiftUI app entry point. ShotSumo is a menu-bar accessory app (LSUIElement): it has no
/// dock icon and no main window at launch. A `MenuBarExtra` provides the status-bar menu and a
/// `Settings` scene provides Preferences. All heavy lifting lives in `AppController`.
@main
struct ShotSumoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("ShotSumo", image: "MenuBarIcon") {
            MenuContent()
        }
        // The main menu bar's consolidated Screenshot menu (issues #161, #168). Declared on a
        // scene so SwiftUI owns and maintains the bar; assigning `NSApp.mainMenu` from AppKit
        // instead meant racing the framework's own rebuilds, and losing. Commands are app-wide,
        // not per-scene — this is attached here only because a scene is what carries them. See
        // `EditorCommands`.
        .commands { EditorCommands() }

        Settings {
            PreferencesView()
        }
        // Pin the Settings window to the form's own size. Without this the scene stays freely
        // resizable and restores whatever (over-large) frame it was last left at.
        .windowResizability(.contentSize)
    }
}

/// Contents of the status-bar menu. Icons match design mockup screen 01.
/// Capture items intentionally have no `keyboardShortcut` — the global hotkeys are owned by
/// `KeyboardShortcuts` (see Shortcuts.swift); wiring a menu key-equivalent would double-fire.
private struct MenuContent: View {
    @Environment(\.openSettings) private var openSettings

    /// Connected displays, pushed in by `didChangeScreenParameters` rather than read from the
    /// body on every open.
    ///
    /// Verified 2026-07-25 with a probe app that clicked its own `MenuBarExtra` status item
    /// twice: the content body ran on the **first** open only — reopening the menu did not
    /// re-evaluate it — and `onAppear` fired exactly once, so neither reopening nor `onAppear`
    /// can reseed a value. What does work: a `@State` mutation re-runs the body even while the
    /// menu is closed, and `onReceive` below does deliver notifications. Hence this state.
    @State private var screens: [NSScreen] = NSScreen.screens

    /// Change token: bumped when any shortcut is rebound so the capture titles below pick up
    /// the new chord. Needed for the same reason as `screens` — the body would otherwise keep
    /// the titles it computed on the first menu open.
    @State private var shortcutRevision = 0

    /// The four capture hotkeys' currently bound shortcuts, snapshotted so the
    /// `UserDefaults.didChangeNotification` handler below can tell an actual rebind apart from an
    /// unrelated write into the same preference domain.
    ///
    /// `KeyboardShortcuts` persists into `UserDefaults.standard`, so a rebind does fire that
    /// notification — but so does everything else this app writes there, including
    /// `lastUsedTool`/`lastUsedColorIndex`/`lastUsedSizeIndex` (issue #203), which
    /// `EditorToolbar` updates on every single toolbar tap while an editor is open. Bumping
    /// `shortcutRevision` unconditionally on that notification re-ran this body — for a *closed*
    /// menu — on every stroke-width click during drawing. Comparing the actual shortcut values
    /// here, rather than switching to `KeyboardShortcuts`' own `.shortcutByNameDidChange`
    /// notification, is deliberate: that notification's name and its `NotificationUserInfoKey` are
    /// both `internal` to the package (checked against the vendored 3.x source under
    /// `SourcePackages/checkouts/KeyboardShortcuts`), not exported as public API, so relying on the
    /// raw string would mean depending on an implementation detail a future release is free to
    /// rename without notice. `getShortcut(for:)` is public and is the supported way to read what's
    /// bound.
    @State private var boundShortcuts = MenuContent.currentShortcuts()

    /// Change token for the remembered region (issue #199), bumped from
    /// `LastRegionStore.didChangeNotification`. Needed for exactly the reason `screens` and
    /// `shortcutRevision` are: the body runs on the first menu open only, so "Capture Same Region
    /// Again" would stay greyed out forever if its enablement were computed once and never
    /// invalidated.
    @State private var lastRegionRevision = 0

    var body: some View {
        Group {
            // Read the revision token so SwiftUI records it as a dependency of this body —
            // a written-but-never-read @State does not invalidate the view, and the whole
            // point of the token is to recompute `title(_:for:)` after a rebind.
            let _ = shortcutRevision

            Button {
                AppController.shared.capture(.region)
            } label: {
                Label(title("Capture", for: .captureRegion), systemImage: "viewfinder")
            }

            Button {
                AppController.shared.capture(.window)
            } label: {
                Label(title("Capture Window", for: .captureWindow), systemImage: "macwindow")
            }

            fullScreenCaptureItem

            repeatRegionCaptureItem

            Divider()

            // Accessory (LSUIElement) apps have no dock icon or foreground presence, so
            // `SettingsLink` alone can open the Settings window behind other apps (or not
            // bring it to front at all). Activate the app first, then open Settings.
            Button {
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            } label: {
                Label("Preferences…", systemImage: "gearshape")
            }
            .keyboardShortcut(",", modifiers: .command)

            Divider()

            // About / Rate / Visit Website — a closed, final block (issue #258): the menu is
            // capture verbs + Preferences + exactly these three + Quit, and nothing else is meant
            // to be added here later.
            // Opens the standard AppKit about panel rather than building a second one. The SwiftUI
            // application menu already carries its own standard "About ShotSumo" item, so this
            // makes the status-item menu agree with it instead of offering a different About
            // experience depending on which menu the click came from. The panel is drawn by the
            // system straight from the bundle's own stamped version — it does not duplicate the
            // version/links block Preferences' About section already shows (issue #163); building
            // a second copy of that block was explicitly ruled out (issue #258).
            Button {
                // Same reasoning as Preferences above: an LSUIElement accessory app has no
                // foreground presence, so the panel needs the app activated first or it can open
                // behind everything.
                NSApp.activate(ignoringOtherApps: true)
                NSApplication.shared.orderFrontStandardAboutPanel(nil)
            } label: {
                Label("About ShotSumo", systemImage: "info.circle")
            }

            Button {
                NSWorkspace.shared.open(LegalLinks.rateOnAppStore)
            } label: {
                Label("Rate…", systemImage: "star")
            }

            Button {
                NSWorkspace.shared.open(LegalLinks.website)
            } label: {
                Label("Visit the ShotSumo Website…", systemImage: "globe")
            }

            Divider()

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Label("Quit ShotSumo", systemImage: "rectangle.portrait.and.arrow.right")
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: NSApplication.didChangeScreenParametersNotification
            )
        ) { _ in
            screens = NSScreen.screens
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            let current = Self.currentShortcuts()
            guard current != boundShortcuts else { return }
            boundShortcuts = current
            shortcutRevision += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: LastRegionStore.didChangeNotification)) { _ in
            lastRegionRevision += 1
        }
    }

    /// "Capture Same Region Again" — re-shoots the rectangle the last region capture used
    /// (issue #199).
    ///
    /// **Disabled, not hidden**, until a region has been captured in this session (and while the
    /// display it was taken on is unplugged). An item that appears and disappears teaches nobody
    /// the feature exists; a greyed one is how a reader finds out there is something to unlock and
    /// what unlocks it.
    @ViewBuilder
    private var repeatRegionCaptureItem: some View {
        // Read both tokens so SwiftUI records them as dependencies: `lastRegionRevision` for the
        // enablement below, `screens` because an unplugged display is the other way it can flip.
        let _ = lastRegionRevision
        let _ = screens

        Button {
            AppController.shared.captureLastRegion()
        } label: {
            Label(
                title("Capture Same Region Again", for: .captureLastRegion),
                systemImage: "arrow.counterclockwise"
            )
        }
        .disabled(!LastRegionStore.shared.canRepeat)
    }

    /// Menu title plus the currently bound hotkey, e.g. "Capture Window (⇧⌘7)". An unbound
    /// shortcut (the default for window / full-screen capture) shows the plain title.
    private func title(_ base: String, for name: KeyboardShortcuts.Name) -> String {
        guard let shortcut = KeyboardShortcuts.getShortcut(for: name) else { return base }
        return "\(base) (\(shortcut.description))"
    }

    /// The four capture hotkeys' currently bound shortcuts, in a fixed order — see
    /// `boundShortcuts` above for why this is compared rather than the notification's mere
    /// presence.
    private static func currentShortcuts() -> [KeyboardShortcuts.Shortcut?] {
        [.captureRegion, .captureWindow, .captureFullScreen, .captureLastRegion].map {
            KeyboardShortcuts.getShortcut(for: $0)
        }
    }

    /// Full-screen capture entry/entries.
    ///
    /// Displays come from `screens` above (live, not hardcoded). One monitor → a single
    /// "Capture Full Screen" item (main display). Multiple monitors → one top-level row **per
    /// display** (no nested submenu — nested `Menu` in `MenuBarExtra` clips off-screen when the
    /// editor window is small / near the edge).
    @ViewBuilder
    private var fullScreenCaptureItem: some View {
        if screens.count <= 1 {
            Button {
                AppController.shared.capture(.screen)
            } label: {
                Label(
                    title("Capture Full Screen", for: .captureFullScreen),
                    systemImage: "display"
                )
            }
        } else {
            ForEach(Array(screens.enumerated()), id: \.offset) { index, screen in
                Button {
                    if let id = displayID(of: screen) {
                        AppController.shared.capture(.display(id))
                    } else {
                        AppController.shared.capture(.screen)
                    }
                } label: {
                    Label(
                        "Capture Full Screen — \(displayName(for: screen, at: index))",
                        systemImage: "display"
                    )
                }
            }
        }
    }

    /// The screen's own name (e.g. "Built-in Retina Display"), falling back to a 1-based ordinal
    /// when macOS reports an empty name. Live from `NSScreen.localizedName` — not a fixed list.
    private func displayName(for screen: NSScreen, at index: Int) -> String {
        let name = screen.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Display \(index + 1)" : name
    }

    /// The CGDirectDisplayID backing an NSScreen, so we can route a menu click to `.display(id)`.
    private func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
