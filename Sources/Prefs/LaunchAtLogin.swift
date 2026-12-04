import Foundation
import ServiceManagement

/// Whether ShotSumo launches automatically when the user logs in (issue #347) — a thin wrapper
/// over `SMAppService.mainApp` (`ServiceManagement`, macOS 13+). Sandbox-legal, needs no
/// entitlement and no separate helper bundle, unlike the deprecated `SMLoginItemSetEnabled`.
///
/// **Deliberately not a `SettingsStore` key — the system is the source of truth, not
/// `UserDefaults`.** Every other Preferences row owns a stored value it is free to read and write
/// on its own; this one does not, for two reasons specific to a login item:
/// - The user can remove it from System Settings > General > Login Items at any time, entirely
///   outside the app. A mirrored bool would then lie the moment that happens — the Preferences row
///   would keep showing "on" for an item the system had already turned off behind the app's back.
/// - `SettingsBackup`/`SettingsSnapshot` restore every stored preference verbatim (issue #297).
///   Replaying an export must never silently register the app to launch at login on a machine the
///   user never asked that of, so this state has to live outside both — the same treatment
///   `SettingsSnapshot.swift`'s own header gives `outputFolder`'s bookmark and the purchase/
///   entitlement state: not "a preference" in the sense that type restores.
///
/// `SMAppService.mainApp.status` is read fresh every time — nothing here is cached.
enum LaunchAtLogin {
    /// The row-level state Preferences actually needs, mapped from `SMAppService.Status` by the
    /// pure function below rather than switching on the framework type directly in SwiftUI.
    enum State: Equatable {
        /// Registered and approved — the login item is live and will run at the next login.
        case enabled
        /// Not registered. The default state, and what a fresh install starts in: issue #347
        /// requires opt-in, off by default, so the app never becomes a login item on its own.
        case disabled
        /// Registered, but the user has not approved it (or has revoked approval) in
        /// System Settings > General > Login Items. Flipping the app's own toggle again does
        /// nothing further here — only System Settings can move this state.
        case requiresApproval
        /// The service can't be used right now — reserved for a future `SMAppService.Status` case
        /// this build doesn't know about (`@unknown default`). Nothing to toggle.
        case unavailable
    }

    /// Pure mapping from `SMAppService.Status` to `State` — the one piece of this file that can be
    /// unit-tested without touching the real service. `SMAppService.Status` is not documented as
    /// frozen, so `@unknown default` maps any case a future SDK adds to `.unavailable` rather than
    /// trapping or silently miscounting it as enabled.
    static func state(for status: SMAppService.Status) -> State {
        switch status {
        case .enabled:
            return .enabled
        case .notRegistered, .notFound:
            // `.notRegistered` is the documented default for a never-registered main app; `.notFound`
            // is what many installs report on first run before `register()` has ever been called
            // (issue #369) — both mean "off and toggleable", not broken.
            return .disabled
        case .requiresApproval:
            return .requiresApproval
        @unknown default:
            return .unavailable
        }
    }

    /// The live state, read straight from `SMAppService.mainApp.status`.
    static var current: State {
        state(for: SMAppService.mainApp.status)
    }

    /// Registers or unregisters ShotSumo as a login item. Both `register()` and `unregister()`
    /// throw (the user denied it, the app bundle isn't signed correctly, ServiceManagement
    /// couldn't reach launchd, …) — this propagates rather than swallowing the error, so the
    /// caller can surface exactly what went wrong instead of the toggle silently reverting with no
    /// explanation (issue #347's own requirement).
    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    /// Deep-links to System Settings > General > Login Items — offered for the `.requiresApproval`
    /// row state, where the item is already registered and only the user's approval there can move
    /// it further; flipping ShotSumo's own toggle again has nothing left to do.
    static func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
