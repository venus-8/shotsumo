import AppKit
import SwiftUI

/// The app's **Screenshot** menu — the one place all five of the editor's verbs live.
///
/// Issue #155 put Save and Copy in a menu bar at all: the two actions the editor exists for were
/// otherwise reachable only through `⌘S` / `⌘C` and two icon-only toolbar buttons whose meaning
/// had to be inferred from a tooltip. It filled that in by replacing the standard File and Edit
/// groups (`.saveItem`, `.undoRedo`, `.pasteboard`) — Save/Close under File, Undo/Redo/Copy under
/// Edit — which is document-editor convention this app doesn't fit: there is no document, nothing
/// to open, nothing to paste into. Issue #168 collapses that into a single `CommandMenu`, because
/// splitting the two verbs the editor exists for (Save, Copy) across two menus on the grounds that
/// one is spelled "Save" and the other "Copy" was noise dressed up as convention, and File/Edit
/// with two and three items respectively is a bad menu bar regardless.
///
/// The name is **"Screenshot"**: every verb here (Save, Copy, Undo, Redo, Close) acts on the
/// screenshot currently open in the editor, and that is the word the app already uses for it
/// everywhere else (the capture verbs, the window's own title). "Editor" was the other candidate,
/// but it names the *tool*, not the *thing being acted on* — a user reaching for "how do I save
/// this" is thinking about the screenshot, not the editor.
///
/// Still declared as SwiftUI `Commands` rather than an `NSMenu` assigned to `NSApp.mainMenu`
/// (issue #161): in a SwiftUI `App` that object belongs to the framework, which rebuilds and
/// reinstalls it on its own schedule. A menu assigned at launch was silently replaced later in the
/// session, so the shipped bar had no File and no Edit at all. Declaring the items instead of
/// assigning them hands the framework the same information and leaves nothing to overwrite.
///
/// Removing File and Edit turned out to need two different techniques, found only by dumping the
/// live `NSApp.mainMenu` from a hosted test rather than trusting how #161 described it — the same
/// technique that caught #161 in the first place:
///
/// - **File** really does disappear by simply not filling `.saveItem`: SwiftUI has no default
///   content for it with no `WindowGroup` scene in the app, so an unfilled placement means an
///   empty menu, which SwiftUI omits.
/// - **Edit does not work that way.** Leaving `.undoRedo` / `.pasteboard` unfilled does *not*
///   remove Edit — SwiftUI falls back to its own default content for those placements (the
///   standard `undo:`/`redo:`/`cut:`/`copy:`/`paste:`/`delete:`/`selectAll:` items), and AppKit
///   layers its own automatic AutoFill/Start Dictation/Emoji & Symbols items on top of that. The
///   result is a full, real Edit menu — not empty, just none of it ours. Making Edit disappear
///   needs an *explicit empty* `CommandGroup(replacing: .undoRedo) {}` and
///   `CommandGroup(replacing: .pasteboard) {}`, which suppress that default content before Edit
///   itself is dropped for having nothing left in it.
///
/// A custom `CommandMenu` lands **after View** in the bar — measured order is
/// `ShotSumo ▸ View ▸ Screenshot ▸ Window ▸ Help`, no File or Edit present — confirmed the same
/// way, since SwiftUI documents no fixed position for one. `MainMenuTests` asserts both findings.
///
/// Everything else in the bar — the application menu (About / Settings… / Hide / Quit), View,
/// Window and Help — is SwiftUI's own and deliberately left alone; `⌘,` and `⌘Q` keep coming from
/// there and from the status-bar menu.
///
/// `ActivationPolicy` is still what makes the bar *visible*: `.accessory` is defined as having
/// neither a Dock icon nor a menu bar, and `.regular` is the only policy that grants one, so the
/// app is promoted for as long as one of its windows is open. That trade-off is unchanged by this
/// file; see `ActivationPolicy` for it.
struct EditorCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .undoRedo) {}
        CommandGroup(replacing: .pasteboard) {}

        CommandMenu("Screenshot") {
            EditorMenuItem(title: "Save", key: "s", action: #selector(EditorWindowController.saveCapture(_:)))
            EditorMenuItem(title: "Copy", key: "c", action: #selector(EditorWindowController.copyCapture(_:)))
            Divider()
            EditorMenuItem(title: "Undo", key: "z", action: #selector(EditorWindowController.undoAnnotation(_:)))
            EditorMenuItem(
                title: "Redo",
                key: "z",
                modifiers: [.command, .shift],
                action: #selector(EditorWindowController.redoAnnotation(_:))
            )
            Divider()
            // Carried over from the File menu this replaces: with no `WindowGroup` scene in the
            // app, nothing else supplies a Close item, and `⌘W` on the editor window would go with
            // it. `performClose:` is AppKit's own window action, so this closes whichever of the
            // app's windows is key (editor or Preferences) with no code of ours in the path.
            EditorMenuItem(
                title: "Close",
                key: "w",
                action: #selector(NSWindow.performClose(_:)),
                enablement: .anyKeyWindow
            )
        }
    }
}

// MARK: - Items

/// One menu item, dispatched through the responder chain and enabled from `EditorCommandState`.
///
/// A `View` rather than a bare `Button` in the command builder above so the enablement below is
/// read inside a view body, which is where SwiftUI's observation of `EditorCommandState` is
/// established.
private struct EditorMenuItem: View {
    /// What decides whether the item is active.
    enum Enablement {
        /// The verb behind `action` can act on the key editor — see `EditorCommandAvailability`.
        case editorVerb
        /// Any of the app's windows is key. Only Close, which is not an editor verb.
        case anyKeyWindow
    }

    let title: String
    let key: KeyEquivalent
    var modifiers: EventModifiers = .command
    let action: Selector
    var enablement: Enablement = .editorVerb

    var body: some View {
        // Sent to `nil`, i.e. resolved through the key window's responder chain (first responder →
        // … → window → window controller), exactly as a nil-target `NSMenuItem` would be. Not
        // `AppController.shared.frontEditor`: that is the most recently *opened* editor, which is
        // not necessarily the one the user is working in when several are on screen. The chain
        // always reaches the key one.
        Button(title) { NSApp.sendAction(action, to: nil, from: nil) }
            .keyboardShortcut(key, modifiers: modifiers)
            .disabled(!isEnabled)
    }

    private var isEnabled: Bool {
        let state = EditorCommandState.shared
        switch enablement {
        case .editorVerb: return state.availability.allows(action)
        case .anyKeyWindow: return state.hasKeyWindow
        }
    }
}

// MARK: - Enablement

/// What the key editor window can do at this moment.
///
/// The one place the conditions live. `EditorWindowController` builds it from its own state and
/// answers `NSMenuItemValidation` from it, and the menu items above are greyed out from the same
/// value — so an item is never enabled on a rule the controller itself would refuse.
struct EditorCommandAvailability: Equatable, Sendable {
    /// False while an export is already in flight: `EditorWindowController.export(_:)` refuses an
    /// overlapping one, so an enabled Save or Copy would be a lie for that moment.
    var canExport = false
    var canUndo = false
    var canRedo = false

    /// Nothing can act — no editor window is key.
    static let none = EditorCommandAvailability()

    /// Whether the verb behind a menu action can act right now. Actions this does not know about
    /// are left alone (`true`), so it can back `NSMenuItemValidation` unchanged.
    func allows(_ action: Selector?) -> Bool {
        switch action {
        case #selector(EditorWindowController.saveCapture(_:)),
             #selector(EditorWindowController.copyCapture(_:)):
            return canExport
        case #selector(EditorWindowController.undoAnnotation(_:)):
            return canUndo
        case #selector(EditorWindowController.redoAnnotation(_:)):
            return canRedo
        default:
            return true
        }
    }
}

/// Live enablement for the menu items above.
///
/// AppKit menus resolve a nil-target item through the responder chain and ask the object they land
/// on to validate it, which is what made the previous, hand-built menu enable and disable itself.
/// SwiftUI's items are not nil-target — the framework owns them — so nothing consults the chain
/// and `.disabled(…)` has to be driven from real state. This is that state: recomputed from the
/// key window whenever something that could change it happens, and observed by the item views.
///
/// Measured on this SDK (2026-08-28, in the hosted unit suite): a change here re-runs the item
/// views immediately — and only the ones that actually read the property that changed — but the
/// live `NSMenuItem` is not touched until AppKit sends the menu's delegate `menuNeedsUpdate:`,
/// i.e. as the menu is about to be shown. That is early enough for every use, and it is why
/// `MainMenuTests` asserts the items' state as first realized rather than watching one enable.
///
/// It is a cache, and a stale one cannot silence the app: `CanvasView.handleEditorKeyEquivalent`
/// still claims `⌘S` / `⌘C` / `⌘Z` at window level, so those keep working even in the window
/// between a change and the recompute below.
@MainActor
@Observable
final class EditorCommandState {
    static let shared = EditorCommandState()

    private(set) var availability = EditorCommandAvailability.none
    private(set) var hasKeyWindow = false

    @ObservationIgnored private var isObserving = false

    private init() {}

    /// Starts observing what can change the answer. Safe to call more than once; only the first
    /// call binds.
    func start() {
        guard !isObserving else { return }
        isObserving = true
        let center = NotificationCenter.default
        for name in [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.willCloseNotification,
        ] {
            // The notification itself is never touched, so nothing non-`Sendable` crosses out of
            // this `@Sendable` closure — only the hop back to the main actor below, which is also
            // what defers the recompute (see `setNeedsRefresh()`).
            center.addObserver(forName: name, object: nil, queue: nil) { _ in
                Self.setNeedsRefresh()
            }
        }
        refresh()
    }

    /// Recomputes on the next main-actor turn rather than now.
    ///
    /// `willClose` fires while the window is still on screen and still key, and `didResignKey`
    /// before the next window has taken over — reading `NSApp.keyWindow` from either would answer
    /// about the state being left, not the one being entered.
    nonisolated static func setNeedsRefresh() {
        Task { @MainActor in shared.refresh() }
    }

    /// Recomputes from the key window. The key window's controller is the same object the responder
    /// chain reaches, so what is shown as enabled is what the dispatch above would actually run.
    ///
    /// Assignment is guarded by a comparison: an unchanged value written to an observed property
    /// still invalidates every item view, and this runs on every window focus change.
    func refresh() {
        let key = NSApp.keyWindow
        let next = (key?.windowController as? EditorWindowController)?.commandAvailability ?? .none
        if availability != next { availability = next }
        if hasKeyWindow != (key != nil) { hasKeyWindow = key != nil }
    }
}
