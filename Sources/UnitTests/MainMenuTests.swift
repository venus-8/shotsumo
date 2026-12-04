import AppKit
import XCTest

@testable import ShotSumo

/// The main menu bar's consolidated **Screenshot** menu (issues #155, #161, #168).
///
/// Worth asserting only because this suite is hosted *inside* a real ShotSumo process (see
/// `TestSupport`): `NSApp.mainMenu` here is the bar the app actually builds, not one the test
/// constructed. #161 was precisely a bar that existed in the source and not on screen — the menu
/// was built as an `NSMenu` and assigned to `NSApp.mainMenu`, which in a SwiftUI `App` is an
/// object the framework owns and rebuilds, so ours was replaced later in the session and the
/// shipped app had no File and no Edit at all. Declaring it as `Commands` (`EditorCommands`) is
/// what these assertions guard.
///
/// #168 folded the two-and-three-item File and Edit menus that resulted into one **Screenshot**
/// menu holding all five verbs. The surprise measured while doing that, worth recording because it
/// contradicts the note the issue shipped with: simply not filling `.undoRedo` / `.pasteboard`
/// does **not** make Edit disappear — SwiftUI falls back to its own default content for those
/// placements (system `undo:`/`redo:`/`cut:`/`copy:`/`paste:`/`delete:`/`selectAll:` items, plus
/// AppKit's own automatic AutoFill/Start Dictation/Emoji & Symbols injection), so Edit came back
/// with a full standard text-editing menu instead of vanishing. `.saveItem` behaved as documented
/// (no default content with no `WindowGroup` scene, so File really did disappear unfilled), but
/// Edit needed `CommandGroup(replacing: .undoRedo) {}` and `CommandGroup(replacing: .pasteboard)
/// {}` — explicitly empty, not just omitted — to suppress the default content before Edit
/// vanished too. `testFileAndEditMenusAreGone` below is what would have caught this had it been
/// missed.
///
/// What they cannot guard: that the bar is **painted**. That needs the app promoted to `.regular`
/// with a window open, i.e. a human looking at the screen.
@MainActor
final class MainMenuTests: XCTestCase {
    // MARK: - Shape

    /// All five editor verbs live in one menu, with their keyboard shortcuts unchanged from the
    /// File/Edit split this replaces.
    func testScreenshotMenuOffersAllFiveVerbs() throws {
        let save = try item("Save", in: "Screenshot")
        XCTAssertEqual(save.keyEquivalent, "s")
        XCTAssertEqual(save.keyEquivalentModifierMask, .command)

        let copy = try item("Copy", in: "Screenshot")
        XCTAssertEqual(copy.keyEquivalent, "c")
        XCTAssertEqual(copy.keyEquivalentModifierMask, .command)

        let undo = try item("Undo", in: "Screenshot")
        XCTAssertEqual(undo.keyEquivalent, "z")
        XCTAssertEqual(undo.keyEquivalentModifierMask, .command)

        let redo = try item("Redo", in: "Screenshot")
        XCTAssertEqual(redo.keyEquivalent, "z")
        XCTAssertEqual(redo.keyEquivalentModifierMask, [.command, .shift])

        let close = try item("Close", in: "Screenshot")
        XCTAssertEqual(close.keyEquivalent, "w")
        XCTAssertEqual(close.keyEquivalentModifierMask, .command)
    }

    /// The whole point of #168: no near-empty standard File or Edit menu is left behind. See the
    /// class doc for why this needed an explicit empty `CommandGroup(replacing:)` rather than
    /// simply not filling those placements.
    func testFileAndEditMenusAreGone() {
        let titles = NSApp.mainMenu?.items.map(\.title) ?? []
        XCTAssertFalse(titles.contains("File"), "File should no longer exist in the menu bar: \(titles)")
        XCTAssertFalse(titles.contains("Edit"), "Edit should no longer exist in the menu bar: \(titles)")
        XCTAssertTrue(titles.contains("Screenshot"), "The consolidated menu should exist: \(titles)")
    }

    // MARK: - Enablement

    /// No editor window is key during a test run — this suite never makes one key, deliberately —
    /// so the four editor verbs must all read as unavailable. Close is not an editor verb (see
    /// `EditorCommandAvailability`) and is left out here for that reason.
    ///
    /// "Not actionable" rather than `isEnabled == false` because SwiftUI has two ways to say it:
    /// measured on this SDK, a disabled command item carries **no action at all** (force the items
    /// enabled and a `menuAction:` appears on each of them). Either spelling means the same thing
    /// to the user, and asserting the meaning rather than the spelling keeps this from failing on
    /// an implementation detail.
    ///
    /// This is the item's state as first realized. Also measured on this SDK: SwiftUI pushes a
    /// later change into the live `NSMenuItem` when AppKit sends the menu's delegate
    /// `menuNeedsUpdate:`, i.e. as the menu is about to be shown — so nothing here can observe an
    /// item enabling, and a test asserting the *change* would be asserting the harness.
    func testEditorItemsAreNotActionableWithNoEditorKey() throws {
        for title in ["Save", "Copy", "Undo", "Redo"] {
            let item = try item(title, in: "Screenshot")
            XCTAssertFalse(
                item.isEnabled && item.action != nil,
                "Screenshot ▸ \(title) must not be actionable with no editor window key"
            )
        }
    }

    /// The conditions behind every greyed-out editor item, in the one place they live.
    func testAvailabilityGatesEachVerbOnItsOwnState() {
        let save = #selector(EditorWindowController.saveCapture(_:))
        let copy = #selector(EditorWindowController.copyCapture(_:))
        let undo = #selector(EditorWindowController.undoAnnotation(_:))
        let redo = #selector(EditorWindowController.redoAnnotation(_:))

        let none = EditorCommandAvailability.none
        XCTAssertFalse(none.allows(save))
        XCTAssertFalse(none.allows(copy))
        XCTAssertFalse(none.allows(undo))
        XCTAssertFalse(none.allows(redo))

        let mid = EditorCommandAvailability(canExport: true, canUndo: true, canRedo: false)
        XCTAssertTrue(mid.allows(save))
        XCTAssertTrue(mid.allows(copy))
        XCTAssertTrue(mid.allows(undo))
        XCTAssertFalse(mid.allows(redo), "Redo follows the redo stack, not the undo stack")

        // Actions this does not know about are left alone, which is what lets the same value back
        // `NSMenuItemValidation` for every other item that reaches the editor through the chain.
        XCTAssertTrue(none.allows(#selector(NSWindow.performClose(_:))))
        XCTAssertTrue(none.allows(nil))
    }

    /// A just-opened editor: something to export, nothing yet to undo.
    ///
    /// The window is never ordered in and never made key, for the same reason as the rest of the
    /// suite — that would take focus and grow a Dock icon for the length of the run.
    func testFreshEditorCanExportButHasNothingToUndo() throws {
        let controller = EditorWindowController(image: try makeFixtureImage(width: 40, height: 30))
        defer { controller.close() }

        let availability = controller.commandAvailability
        XCTAssertTrue(availability.canExport)
        XCTAssertFalse(availability.canUndo)
        XCTAssertFalse(availability.canRedo)
    }

    // MARK: - Helpers

    private func item(_ title: String, in menuTitle: String) throws -> NSMenuItem {
        let holder = try XCTUnwrap(
            NSApp.mainMenu?.items.first { $0.title == menuTitle },
            "The menu bar has no \(menuTitle) menu"
        )
        let menu = try XCTUnwrap(holder.submenu)
        return try XCTUnwrap(
            menu.items.first { $0.title == title },
            "\(menuTitle) has no \(title) item"
        )
    }
}
