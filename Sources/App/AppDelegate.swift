import AppKit
import ImageIO
import KeyboardShortcuts

/// Registers the global capture hotkey and forces accessory (menu-bar-only) activation.
/// `@MainActor`: all delegate work, and the UITest command-file dispatch, are UI-bound.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    #if DEBUG
    /// Polls a command file written by the XCUITest host (see `--uitest-cmd-file`).
    private var uitestCommandTimer: Timer?
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A tooltip is the only label the editor's icon-only toolbar controls have, and AppKit's
        // stock hover delay (~2s) is too slow to identify them — the mosaic/pixelate glyph above all.
        // `NSInitialToolTipDelay` is the AppKit default `NSToolTipManager` reads, in
        // milliseconds; *registering* it rather than setting it leaves a user's own
        // `defaults write` override in charge.
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 350])

        let args = ProcessInfo.processInfo.arguments
        #if DEBUG
        // Any `--uitest-*` launch argument means XCUITest owns this process. Skip the
        // single-instance hand-off so a developer's already-running /Applications build does not
        // kill the test runner, and so scenario relaunches are not mistaken for duplicates.
        // `#if DEBUG` for the same reason as `handleUITestLaunchArguments` below (see e931d1f):
        // a Release/App Store binary must never carry an undocumented launch-argument gate that
        // skips the single-instance hand-off, hotkey registration, or `PurchaseManager.start()`
        // (App Review guideline 2.3.1). The scheme's UI-test action runs `config: Debug`
        // (`project.yml` `schemes.ShotSumo.test`), so XCUITest is unaffected.
        let isUITest = args.contains { $0.hasPrefix("--uitest-") }
        // The unit suite (issue #157) is *hosted by this app*: its bundle is loaded into a real
        // ShotSumo process, so everything below runs for real before a single test does. Two of
        // those things are wrong for a test host, for exactly the reasons the `--uitest-` flags
        // already skip them — see `isTestHost`.
        let isTestHost = Self.isTestHost
        #if PAID_SURFACE
        // Neither test process calls `PurchaseManager.start()` (see below), so neither has any
        // resolved entitlement for `AccessGate` to consult — without this the gate would lock the
        // app under test and every capture-path test would fail on a paywall. DEBUG-only on both
        // sides: the flag does not exist in a Release build, so a shipped binary has no
        // launch-argument route past the gate (guideline 2.3.1).
        AccessGate.isBypassedForTesting = isUITest || isTestHost
        #endif
        #else
        let isUITest = false
        let isTestHost = false
        #endif

        if !isUITest, !isTestHost {
            // Single-instance guard: if another copy of ShotSumo (e.g. the /Applications build
            // while an Xcode Debug build is launched) is already running, hand off to it instead
            // of standing up a second menu-bar item and a duplicate global hotkey.
            let bundleID = Bundle.main.bundleIdentifier
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID ?? "")
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if let other = others.first {
                other.activate()
                NSApp.terminate(nil)
                return
            }
        }

        // Belt-and-suspenders alongside LSUIElement: no dock icon, no app switcher entry.
        NSApp.setActivationPolicy(.accessory)

        // Main menu (issue #155): Copy and Save need a labelled, discoverable path, not just two
        // icon-only toolbar buttons and a shortcut you have to already know. The bar itself is
        // declared as SwiftUI commands (see `EditorCommands`) and needs nothing installed here;
        // what does start here is the state its items are enabled from, and `ActivationPolicy`,
        // which promotes the app to `.regular` for as long as a window is open — that is what
        // makes the bar visible. See both types for the trade-off that buys (a Dock icon for that
        // stretch) and why there is no way to have one without the other.
        EditorCommandState.shared.start()
        ActivationPolicy.shared.start()

        // The global hotkeys fire the exact same entry points as the menu capture items.
        // `captureWindow` / `captureFullScreen` / `captureLastRegion` ship unbound (see
        // Shortcuts.swift) — an unbound shortcut never fires, so no special-casing is needed here.
        // Skip registration under UI tests: global hotkeys can steal key events from the runner.
        // Skipped for the unit-test host too: a stray keypress during a run would otherwise fire a
        // real screen capture, and the registration would fight the installed copy for the same
        // combination.
        if !isUITest, !isTestHost {
            KeyboardShortcuts.onKeyDown(for: .captureRegion) {
                AppController.shared.capture(.region)
            }
            KeyboardShortcuts.onKeyDown(for: .captureWindow) {
                AppController.shared.capture(.window)
            }
            KeyboardShortcuts.onKeyDown(for: .captureFullScreen) {
                AppController.shared.capture(.screen)
            }
            KeyboardShortcuts.onKeyDown(for: .captureLastRegion) {
                AppController.shared.captureLastRegion()
            }

            // StoreKit: start the app-lifetime `Transaction.updates` listener and resolve the Pro
            // entitlement once. This has to happen at launch, not when the paywall opens — the
            // entitlement is what the export path reads (synchronously, via `ProEntitlement`), and a
            // renewal or a refund that arrives while the app is running only shows up on that
            // listener. Skipped under XCUITest for the same reason the hotkeys are: no StoreKit
            // configuration is attached to the test run, and nothing in the suite exercises purchase.
            //
            // PAID_SURFACE gate (issue #125): 1.0.0 ships free and must make no network calls at
            // all, so `PurchaseManager` (and StoreKit with it) compiles out entirely — there is
            // nothing to start. See project.yml's PAID_SURFACE comment for how 2.0 turns it back on.
            #if PAID_SURFACE
            PurchaseManager.shared.start()
            #endif
        }

        #if DEBUG
        handleUITestLaunchArguments(args)
        #endif
    }

    // App ▸ Settings… (⌘,) used to be routed through a `showSettingsFromMainMenu(_:)` here, because
    // the hand-built menu (issue #155) needed a target for it. That item is SwiftUI's own again
    // since #161 — the application menu is not among the ones `EditorCommands` declares — and it
    // reaches the `Settings` scene without help, so nothing is left for the delegate to do. The
    // status-bar menu's own Preferences… item (`ShotSumoApp`) is unchanged.

    // MARK: - Test-host detection

    #if DEBUG
    /// True when this process was launched to *host* a test bundle rather than to be used.
    ///
    /// `ShotSumoUnitTests` (issue #157) is a hosted unit-test target: XCTest loads its bundle into
    /// a real, signed ShotSumo process, which is what gives the tests the app's identity,
    /// entitlements and container. The cost is that `applicationDidFinishLaunching` runs in full
    /// first, and two things it does are wrong there:
    ///
    ///  • **The single-instance hand-off** would make the test host terminate *itself* the moment
    ///    the developer happens to have the `/Applications` build running — the suite would report
    ///    zero tests run, with nothing in the output pointing at the cause.
    ///  • **Global hotkey registration** would let a keypress during a run fire a real screen
    ///    capture, and would fight the installed copy for the same key combination.
    ///
    /// Both are the same reasons the `--uitest-` launch flags already skip them; only the way the
    /// process is recognised differs, because a test host is launched by `xcodebuild` and takes no
    /// arguments of ours. XCTest puts these variables in the host's environment. Three names rather
    /// than one is deliberate: Xcode has moved which of them it populates between releases, and a
    /// stale name here degrades into the self-termination above, which looks like anything but its
    /// own cause.
    ///
    /// `#if DEBUG` for the same reason as `handleUITestLaunchArguments` below: a Release/App Store
    /// binary must carry no undocumented gate that changes launch behaviour (App Review guideline
    /// 2.3.1). The scheme's test action runs `config: Debug` (`project.yml` `schemes.ShotSumo.test`).
    private static var isTestHost: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
    }
    #endif

    // MARK: - UI-test launch hooks

    #if DEBUG
    /// Minimal, argument-gated hooks for XCUITest, compiled only into Debug builds. The `#if
    /// DEBUG` is possible because XcodeGen's built-in Debug preset defines
    /// `SWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG` at the project level even though
    /// `project.yml` never sets it explicitly — verified in the generated
    /// `ShotSumo.xcodeproj/project.pbxproj:474`, inside the project's Debug
    /// `XCBuildConfiguration` (the same mechanism `ProEntitlement`'s tier override already relies
    /// on). The scheme's UI-test action runs `config: Debug` (see `project.yml`'s
    /// `schemes.ShotSumo.test`), so XCUITest always builds against a binary that has these hooks;
    /// a Release/App Store build never compiles them in at all, so there is nothing here for App
    /// Review to flag as a hidden or undocumented feature. The argument-presence guard stays too,
    /// belt-and-suspenders: a Debug build launched normally (menu, hotkey, Dock) never passes
    /// these flags, so the hooks are inert even there.
    ///
    /// Two flags remain, and they are consumed together: `--uitest-editor <png>` opens the editor
    /// on a fixture capture, and `--uitest-cmd-file <path>` installs the command-file poller that
    /// selects a tool. `--uitest-open-settings` and `--uitest-output-folder` were removed in issue
    /// #157 along with the scenarios that used them — Preferences persistence and the export path
    /// are now asserted in-process by `ShotSumoUnitTests`, which needs no launch argument because
    /// it *is* the app.
    private func handleUITestLaunchArguments(_ args: [String]) {
        if let path = Self.value(after: "--uitest-editor", in: args) {
            // Cross-process command bridge via a small file the test host writes into. Title-bar
            // toolbar buttons and the main menu both fail under XCUITest for this LSUIElement app
            // (no hit-testing into NSToolbar icons; menu bar traversal dies with "open menu during
            // menu traversal"). DistributedNotificationCenter is also unreliable from the sandboxed
            // UITest runner, so a polled command file is the deterministic channel.
            if let cmdFile = Self.value(after: "--uitest-cmd-file", in: args) {
                installUITestCommandFilePoller(path: cmdFile)
            }
            // Hop to the next main-actor turn so SwiftUI has finished scene setup before we
            // present a window. `Task { @MainActor in }` also satisfies Swift 6 isolation for
            // `AppController.openEditor`.
            Task { @MainActor in
                Self.openEditorFromFixture(path: path)
            }
        }
    }

    /// Loads a PNG fully into memory (same eager-decode discipline as `ScreenCapture`) and opens
    /// the editor via the production `openEditor(with:)` path. `@MainActor` because
    /// `AppController` is main-actor isolated (UI work).
    @MainActor
    private static func openEditorFromFixture(path: String) {
        let url = URL(fileURLWithPath: path)
        guard let data = try? Data(contentsOf: url) else {
            NSLog("ShotSumo UITest: failed to read fixture at \(path)")
            return
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            NSLog("ShotSumo UITest: not a valid image at \(path)")
            return
        }
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else {
            NSLog("ShotSumo UITest: failed to decode PNG at \(path)")
            return
        }
        AppController.shared.openEditor(with: image)
        // The fixture may be large in pixels but the window can still be narrower than the
        // full title-bar toolbar on a high-DPI display (image points = pixels / backing).
        // Widen so tools / history / export stay on-screen for XCUITest instead of collapsing
        // into the overflow menu (overflow items often report `exists` but are not hittable).
        if let window = NSApp.windows.first(where: { $0.title == "ShotSumo" }) {
            var frame = window.frame
            let minWidth: CGFloat = 960
            if frame.width < minWidth {
                let extra = minWidth - frame.width
                frame.size.width = minWidth
                frame.origin.x = max(0, frame.origin.x - extra / 2)
                window.setFrame(frame, display: true)
            }
        }
    }

    private static func value(after flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag) else { return nil }
        let next = args.index(after: index)
        guard next < args.endIndex else { return nil }
        return args[next]
    }

    // MARK: - UITest command bridge (command file)

    /// Polls `path` every 50ms. When the test host writes a one-line command and the file appears,
    /// we consume it (delete) and dispatch to the frontmost editor. Commands: `tool.rectangle`,
    /// `tool.ellipse`, `tool.arrow`, `tool.text`, `tool.step`.
    ///
    /// Tool selection is all that is left here. The bridge also carried `undo` / `redo` / `copy` /
    /// `save` until issue #157 moved those scenarios into the in-process unit suite, which calls
    /// the editor's own methods and needs no cross-process channel at all.
    private func installUITestCommandFilePoller(path: String) {
        // Clear any leftover command from a previous crash so we don't fire it on launch.
        try? FileManager.default.removeItem(atPath: path)
        // `.common` so the timer keeps firing during mouse-tracking / event tracking runs
        // (canvas drag uses tracking, which pauses `.default`-mode timers).
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            let fm = FileManager.default
            guard fm.fileExists(atPath: path),
                  let raw = try? String(contentsOfFile: path, encoding: .utf8)
            else { return }
            try? fm.removeItem(atPath: path)
            let command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !command.isEmpty else { return }
            Task { @MainActor in
                Self.handleUITestCommand(command)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        uitestCommandTimer = timer
    }

    @MainActor
    private static func handleUITestCommand(_ command: String) {
        let editor = AppController.shared.frontEditor
        switch command {
        case "tool.rectangle": editor?.uitestSelectTool(.rectangle)
        case "tool.ellipse": editor?.uitestSelectTool(.ellipse)
        case "tool.arrow": editor?.uitestSelectTool(.arrow)
        case "tool.text": editor?.uitestSelectTool(.text)
        case "tool.step": editor?.uitestSelectTool(.step)
        default:
            NSLog("ShotSumo UITest: unknown command '\(command)'")
        }
    }
    #endif
}
