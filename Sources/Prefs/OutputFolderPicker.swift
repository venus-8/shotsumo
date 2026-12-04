import AppKit

/// The one place that builds the folder-chooser `NSOpenPanel` (issue #166). Two call sites need
/// it — `EditorWindowController.export`, which has to ask on the first ⌘S with nothing configured
/// (or a chosen folder that stopped resolving), and `PreferencesView.chooseFolder`, the explicit
/// "Choose…"/"Change…" button — and before this type they each built their own panel, which is
/// exactly the kind of duplication that lets the two drift out of sync on copy or behavior.
/// `@MainActor` because `NSOpenPanel` is UI.
@MainActor
enum OutputFolderPicker {
    /// Why the chooser is being shown, so `panel.message` can explain instead of the dialog just
    /// appearing out of nowhere. `nil` (used by `PreferencesView`'s deliberate "Change…" click,
    /// where a working folder is already set) leaves `panel.message` unset — the plain "choose a
    /// folder" chrome AppKit already provides is enough when the user asked for this themselves.
    enum Reason {
        /// No folder has ever been chosen — the app has no default location any more.
        case neverChosen
        /// A folder was chosen before, but its bookmark no longer resolves.
        case unavailable

        var message: String {
            switch self {
            case .neverChosen:
                return "Choose a folder for ShotSumo to save screenshots into."
            case .unavailable:
                return "The folder ShotSumo was saving into is no longer available. Choose another."
            }
        }
    }

    /// Directories only, single selection, hinted at the current `outputFolder` when there is one
    /// — same shape every call site needs, built in exactly one place.
    private static func makePanel(reason: Reason?) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if let reason {
            panel.message = reason.message
        }
        if let current = SettingsStore.outputFolder {
            panel.directoryURL = current
        }
        return panel
    }

    /// Presents the chooser as a sheet over `window` — the editor, mid-save — and calls
    /// `completion` with the picked folder, or `nil` on cancel. Persisting the pick is the
    /// caller's job; this type only asks.
    static func presentAsSheet(
        over window: NSWindow,
        reason: Reason?,
        completion: @escaping (URL?) -> Void
    ) {
        let panel = makePanel(reason: reason)
        panel.beginSheetModal(for: window) { response in
            completion(response == .OK ? panel.url : nil)
        }
    }

    /// Presents the chooser modally — Preferences' "Choose…"/"Change…" button, which has no
    /// natural sheet owner — and returns the picked folder, or `nil` on cancel.
    static func presentModally(reason: Reason?) -> URL? {
        let panel = makePanel(reason: reason)
        return panel.runModal() == .OK ? panel.url : nil
    }
}
