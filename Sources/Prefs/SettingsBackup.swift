import AppKit
import KeyboardShortcuts
import UniformTypeIdentifiers

/// The thin layer above `SettingsSnapshot` (issue #297): reads/writes the app's live preference
/// stores — `SettingsStore` and the four capture hotkeys — and presents the export/import panels,
/// the same `NSSavePanel`/`NSOpenPanel` mechanic `Exporter`/`OutputFolderPicker` already use for
/// the save folder. `@MainActor` because panels and `NSAlert` are UI; `currentSnapshot()`/
/// `apply(_:)` don't strictly need it (`SettingsStore` and `KeyboardShortcuts.get/setShortcut` are
/// plain `UserDefaults` reads/writes), but keeping the whole type on one actor matches
/// `OutputFolderPicker` and avoids a caller having to hop for half of it.
@MainActor
enum SettingsBackup {
    /// The four hotkey names `PreferencesView`'s "Capture Hotkeys" section shows a recorder for
    /// (`Shortcuts.swift`). Kept as an explicit list rather than derived from `KeyboardShortcuts`,
    /// which has no API to enumerate the `Name`s an app defines — adding a fifth hotkey needs a
    /// matching addition here, the same manual-sync contract `project.yml`'s `excludes` list
    /// already asks of new test directories.
    private static let hotkeyNames: [KeyboardShortcuts.Name] = [
        .captureRegion, .captureWindow, .captureFullScreen, .captureLastRegion,
    ]

    // MARK: - Snapshot <-> live state

    /// Reads every field `SettingsSnapshot` covers off the live stores, right now.
    static func currentSnapshot() -> SettingsSnapshot {
        var hotkeys: [String: SettingsSnapshot.HotkeyShortcut] = [:]
        for name in hotkeyNames {
            guard let shortcut = KeyboardShortcuts.getShortcut(for: name) else { continue }
            hotkeys[name.rawValue] = SettingsSnapshot.HotkeyShortcut(
                carbonKeyCode: shortcut.carbonKeyCode,
                carbonModifiers: shortcut.carbonModifiers
            )
        }
        return SettingsSnapshot(
            revealInFinderAfterSave: SettingsStore.revealInFinderAfterSave,
            closeEditorAfterCopy: SettingsStore.closeEditorAfterCopy,
            closeEditorAfterSave: SettingsStore.closeEditorAfterSave,
            editorIdleCloseIntervalMinutes: SettingsStore.editorIdleCloseInterval.rawValue,
            spotlightBorderEnabled: SettingsStore.spotlightBorderEnabled,
            saveFormat: SettingsStore.saveFormat.rawValue,
            rememberLastToolAndStyle: SettingsStore.rememberLastToolAndStyle,
            lastUsedTool: SettingsStore.lastUsedTool.rawValue,
            lastUsedColorIndex: SettingsStore.lastUsedColorIndex,
            lastUsedSizeIndex: SettingsStore.lastUsedSizeIndex,
            lastUsedTextSize: Double(SettingsStore.lastUsedTextSize),
            lastUsedStepSizeIndex: SettingsStore.lastUsedStepSizeIndex,
            rememberAspectRatio: SettingsStore.rememberAspectRatio,
            hotkeys: hotkeys
        )
    }

    /// Writes every field of `snapshot` back into the live stores. An unrecognised raw value for
    /// `saveFormat`/`editorIdleCloseIntervalMinutes`/`lastUsedTool` (a case this build removed
    /// since the file was written) falls back the same way a corrupt `UserDefaults` entry already
    /// does in `SettingsStore` — never traps. `lastUsedColorIndex`/`lastUsedSizeIndex` are written
    /// as-is: `SettingsStore`'s own getters already clamp an out-of-range stored index on read, so
    /// there is nothing extra to do here.
    ///
    /// **Never touches entitlement.** Nothing under `Sources/Purchase` is read or written by this
    /// function — see `SettingsBackupTests.testApplyNeverTouchesEntitlementState`.
    static func apply(_ snapshot: SettingsSnapshot) {
        SettingsStore.revealInFinderAfterSave = snapshot.revealInFinderAfterSave
        SettingsStore.closeEditorAfterCopy = snapshot.closeEditorAfterCopy
        SettingsStore.closeEditorAfterSave = snapshot.closeEditorAfterSave
        SettingsStore.editorIdleCloseInterval =
            SettingsStore.EditorIdleCloseInterval(rawValue: snapshot.editorIdleCloseIntervalMinutes) ?? .fifteenMinutes
        SettingsStore.spotlightBorderEnabled = snapshot.spotlightBorderEnabled
        SettingsStore.saveFormat = SettingsStore.ImageFormat(rawValue: snapshot.saveFormat) ?? .png
        SettingsStore.rememberLastToolAndStyle = snapshot.rememberLastToolAndStyle
        SettingsStore.lastUsedTool = Tool(rawValue: snapshot.lastUsedTool) ?? .rectangle
        SettingsStore.lastUsedColorIndex = snapshot.lastUsedColorIndex
        SettingsStore.lastUsedSizeIndex = snapshot.lastUsedSizeIndex
        SettingsStore.lastUsedTextSize = CGFloat(snapshot.lastUsedTextSize)
        SettingsStore.lastUsedStepSizeIndex = snapshot.lastUsedStepSizeIndex
        SettingsStore.rememberAspectRatio = snapshot.rememberAspectRatio

        for name in hotkeyNames {
            guard let stored = snapshot.hotkeys[name.rawValue] else {
                KeyboardShortcuts.setShortcut(nil, for: name)
                continue
            }
            KeyboardShortcuts.setShortcut(
                KeyboardShortcuts.Shortcut(carbonKeyCode: stored.carbonKeyCode, carbonModifiers: stored.carbonModifiers),
                for: name
            )
        }
    }

    // MARK: - Panels (issue #297's mechanic: nothing is written until a panel is answered)

    /// Presents an `NSSavePanel` defaulted to the current save folder, pre-filled with
    /// `SettingsSnapshot.suggestedFilename()`, and writes the current settings to whatever the
    /// user picks. Returns `true` on a completed export, `false` on cancel or failure — a failure
    /// also raises an `NSAlert` naming the problem, the same pattern `AppController`'s capture
    /// failure alert uses.
    @discardableResult
    static func presentExportPanel() -> Bool {
        let panel = NSSavePanel()
        panel.title = "Export ShotSumo Settings"
        panel.nameFieldStringValue = SettingsSnapshot.suggestedFilename()
        panel.allowedContentTypes = [.json]
        if let folder = SettingsStore.outputFolder {
            panel.directoryURL = folder
        }
        guard panel.runModal() == .OK, let url = panel.url else { return false }

        do {
            let data = try currentSnapshot().encoded()
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            presentErrorAlert(
                title: "Couldn't export settings",
                message: "ShotSumo couldn't write the settings file: \(error.localizedDescription)"
            )
            return false
        }
    }

    /// Presents an `NSOpenPanel` filtered to `.json`, decodes what the user picks through
    /// `SettingsSnapshot.decode(from:)`, and — only if that succeeds completely — applies it via
    /// `apply(_:)`. Returns `true` on a completed import, `false` on cancel or failure. A newer
    /// schema version, or a file that isn't a ShotSumo settings export at all, is refused with an
    /// `NSAlert` naming the problem; nothing is applied in either case.
    @discardableResult
    static func presentImportPanel() -> Bool {
        let panel = NSOpenPanel()
        panel.title = "Import ShotSumo Settings"
        panel.allowedContentTypes = [.json]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let folder = SettingsStore.outputFolder {
            panel.directoryURL = folder
        }
        guard panel.runModal() == .OK, let url = panel.url else { return false }

        do {
            let data = try Data(contentsOf: url)
            let snapshot = try SettingsSnapshot.decode(from: data)
            apply(snapshot)
            return true
        } catch let error as SettingsSnapshot.SchemaError {
            presentErrorAlert(title: "Couldn't import settings", message: error.errorDescription ?? "Unknown schema error.")
            return false
        } catch {
            presentErrorAlert(
                title: "Couldn't import settings",
                message: "This file isn't a ShotSumo settings export ShotSumo recognises."
            )
            return false
        }
    }

    private static func presentErrorAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
