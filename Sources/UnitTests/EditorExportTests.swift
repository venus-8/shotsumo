import AppKit
import XCTest

@testable import ShotSumo

/// The export pipeline as the editor drives it: copy onto the pasteboard, save into the configured
/// folder, and the close-or-HUD behaviour each one ends with.
///
/// Moved out of XCUITest (issue #157). These assertions are about bytes and window lifetime, not
/// about anything a person has to see: the UI suite only drove them through a second process
/// because there was nowhere else to run them. In-process they call the same entry points the main
/// menu does — `copyCapture(_:)` / `saveCapture(_:)`, issue #155 — which funnel into the same
/// `export(_:)` the toolbar buttons and ⌘C / ⌘S use, so there is one export path under test and no
/// parallel one built for testing.
///
/// Two pieces of the app's real global state are borrowed and put back: the clipboard
/// (`Exporter.copyToPasteboard` targets `NSPasteboard.general` — the general pasteboard *is* the
/// feature) and the three `UserDefaults` toggles the export path reads. See `TestSupport.swift`.
@MainActor
final class EditorExportTests: XCTestCase {
    /// Fixture pixel size. Small deliberately: each test builds a real editor window and orders it
    /// on screen, so this is both the composite cost and the size of the window that briefly
    /// appears during a `make test` run.
    private static let fixtureWidth = 320
    private static let fixtureHeight = 200

    private static let closeEditorAfterCopyKey = "closeEditorAfterCopy"
    private static let closeEditorAfterSaveKey = "closeEditorAfterSave"
    private static let revealInFinderAfterSaveKey = "revealInFinderAfterSave"
    private static let saveFormatKey = "saveFormat"

    private var defaults = DefaultsSnapshot()
    private var pasteboard = PasteboardSnapshot()
    /// Auto-save target for the run, inside the app's own sandbox container.
    private var saveFolder: URL!
    private var controller: EditorWindowController?

    // `setUp()`/`tearDown()` in their `async` form, not `setUpWithError()`/`tearDownWithError()`:
    // this class is `@MainActor` (the types under test are), and an override of the synchronous
    // XCTest hooks stays `nonisolated`, so every main-actor touch inside it is a Swift 6 warning.
    // The async overrides do pick up the class's isolation. XCTest still runs `tearDown` on every
    // exit path, including an assertion failure that aborts the test.
    override func setUp() async throws {
        continueAfterFailure = false

        // The app's container temporary directory, not `~/Downloads`. In-process the tests inherit
        // ShotSumo's entitlements, so `~/Downloads` would work — but it is the user's real
        // Downloads folder, and the narrowest writable location that needs no entitlement at all is
        // the container's own temp directory. (The XCUITest suite has no such choice: `~/Downloads`
        // is the only place its runner and the app under test can both reach — see
        // `Resources/ShotSumoUITests.entitlements`. Not needing that is the point of this target.)
        saveFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("shotsumo-unit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveFolder, withIntermediateDirectories: true)

        // In-memory only, never written to disk — which is exactly why the save path is pointed at
        // the test folder this way rather than through `SettingsStore.outputFolder`'s setter, whose
        // security-scoped bookmark would land in the app's real preferences and then dangle once
        // this directory is deleted in teardown. See the property's own doc comment.
        SettingsStore.testOutputFolderOverride = saveFolder

        // Reveal-in-Finder is ON by default and would activate Finder in the middle of the run.
        defaults.set(Self.revealInFinderAfterSaveKey, false)

        // Every assertion below is about PNG bytes and `.png` files, and the save format is a real
        // user preference in this same domain (issue #176) — a machine whose owner has picked AVIF
        // would otherwise fail this whole suite. Pinned rather than assumed; the format matrix
        // itself is `ExporterFormatTests`.
        defaults.set(Self.saveFormatKey, SettingsStore.ImageFormat.png.rawValue)

        pasteboard.capture()
    }

    override func tearDown() async throws {
        // Harmless when the test's own assertion already saw it close: the window is
        // `isReleasedWhenClosed = false`, so a second `close()` is a no-op on an already-closed one.
        controller?.close()
        controller = nil

        SettingsStore.testOutputFolderOverride = nil
        defaults.restore()
        pasteboard.restore()
        try? FileManager.default.removeItem(at: saveFolder)
    }

    // MARK: - Copy

    func testCopyPutsAFullResolutionPNGOnThePasteboard() async throws {
        // Keep the window up, so the pasteboard assertions are not racing a teardown.
        defaults.set(Self.closeEditorAfterCopyKey, false)
        let controller = try makeEditor()

        NSPasteboard.general.clearContents()
        controller.copyCapture(nil)

        let copied = await waitUntil { NSPasteboard.general.data(forType: .png) != nil }
        XCTAssertTrue(copied, "Copy should put PNG data on the general pasteboard")

        let data = try XCTUnwrap(NSPasteboard.general.data(forType: .png))
        let size = try XCTUnwrap(pixelSize(ofEncodedImage: data), "Pasteboard PNG did not decode")
        XCTAssertEqual(size.width, Self.fixtureWidth, "Copy must keep the capture's native pixel width")
        XCTAssertEqual(size.height, Self.fixtureHeight, "Copy must keep the capture's native pixel height")
    }

    // MARK: - Save

    func testSaveWritesOnePNGToTheConfiguredFolder() async throws {
        // Keep the window up, so the file-system assertions are not racing a teardown.
        defaults.set(Self.closeEditorAfterSaveKey, false)
        let controller = try makeEditor()

        controller.saveCapture(nil)

        let wrote = await waitUntil { !self.pngs(in: self.saveFolder).isEmpty }
        XCTAssertTrue(wrote, "Save should write a PNG into SettingsStore's resolved output folder")

        let written = pngs(in: saveFolder)
        XCTAssertEqual(written.count, 1, "One save writes exactly one file")
        let data = try Data(contentsOf: try XCTUnwrap(written.first))
        let size = try XCTUnwrap(pixelSize(ofEncodedImage: data), "Saved PNG did not decode")
        XCTAssertEqual(size.width, Self.fixtureWidth, "Save must keep the capture's native pixel width")
        XCTAssertEqual(size.height, Self.fixtureHeight, "Save must keep the capture's native pixel height")
    }

    /// Issue #160's other half, still true after #166 dropped the fallback path entirely: a save
    /// into a folder that resolves fine must be completely unchanged — no extra text, no extra
    /// step, and (per #166) no chooser. `saveFolder` here is `testOutputFolderOverride`, which
    /// `SettingsStore.resolvedOutputFolder` reports as `.resolved` unconditionally (see
    /// `SettingsStore`'s `#if DEBUG` override), so `export(_:)` never takes the
    /// `promptForOutputFolderThenSave()` branch and this exercises the plain save path.
    func testEditorShowsThePlainSavedHUDWhenTheConfiguredFolderResolves() async throws {
        defaults.set(Self.closeEditorAfterSaveKey, false)
        let controller = try makeEditor()

        controller.saveCapture(nil)

        let wrote = await waitUntil { !self.pngs(in: self.saveFolder).isEmpty }
        XCTAssertTrue(wrote, "Save should write a PNG into SettingsStore's resolved output folder")
        let written = try XCTUnwrap(pngs(in: saveFolder).first)

        let shown = await waitUntil { self.hud(in: controller) != nil }
        XCTAssertTrue(shown, "A resolvable save should end in a HUD, same as before this issue")
        let hud = try XCTUnwrap(self.hud(in: controller))
        XCTAssertEqual(hud.accessibilityLabel(), "Saved \(written.path)")
    }

    // MARK: - Close-after-export

    func testEditorClosesAfterCopyWhenTheSettingIsOn() async throws {
        defaults.set(Self.closeEditorAfterCopyKey, true)
        let controller = try makeEditor()
        let closed = CloseFlag()
        controller.onClose = { closed.didClose = true }

        controller.copyCapture(nil)

        // Hoisted out of the assertion: `XCTAssertTrue` takes an autoclosure, which cannot await.
        let didClose = await waitUntil { closed.didClose }
        XCTAssertTrue(didClose, "With closeEditorAfterCopy ON the editor should close itself after a copy")
        XCTAssertFalse(controller.window?.isVisible ?? false, "The window should be off screen")
    }

    /// The negative case needs a positive signal first. Asserting "the window is still open" right
    /// after triggering the copy would pass trivially — the export is asynchronous, so the window
    /// has not had time to close whatever the setting says. The HUD is the proof the export
    /// actually finished, and only then does "still open" mean anything.
    func testEditorStaysOpenAndShowsTheHUDAfterCopyWhenTheSettingIsOff() async throws {
        defaults.set(Self.closeEditorAfterCopyKey, false)
        let controller = try makeEditor()

        controller.copyCapture(nil)

        let shown = await waitUntil { self.hud(in: controller) != nil }
        XCTAssertTrue(shown, "With closeEditorAfterCopy OFF the copy should end in a HUD instead of a close")
        let hud = try XCTUnwrap(self.hud(in: controller))
        XCTAssertEqual(hud.accessibilityLabel(), "Copied to clipboard")
        XCTAssertTrue(controller.window?.isVisible ?? false, "The editor must still be open")
    }

    func testEditorClosesAfterSaveWhenTheSettingIsOn() async throws {
        defaults.set(Self.closeEditorAfterSaveKey, true)
        let controller = try makeEditor()
        let closed = CloseFlag()
        controller.onClose = { closed.didClose = true }

        controller.saveCapture(nil)

        let didClose = await waitUntil { closed.didClose }
        XCTAssertTrue(didClose, "With closeEditorAfterSave ON the editor should close itself after a save")
        XCTAssertFalse(controller.window?.isVisible ?? false, "The window should be off screen")
        // The close must not have cost the file: the export completes before the window teardown.
        XCTAssertEqual(pngs(in: saveFolder).count, 1, "Closing after save must still leave the PNG")
    }

    // MARK: - Helpers

    /// Reference box for the `onClose` callback, so the flag a test waits on is not a local `var`
    /// captured by an escaping closure.
    private final class CloseFlag {
        var didClose = false
    }

    /// A real editor over a fixture capture, ordered on screen but **never made key**.
    ///
    /// Visible, because the close-after-export assertions check `window.isVisible` and a window
    /// that was never ordered in reports `false` from the start — the assertion would pass without
    /// proving anything. Not key, because making it key would promote the app out of `.accessory`
    /// and put a Dock icon up for the length of the run (see `ActivationPolicy`).
    ///
    /// `AppController.openEditor(with:)` is deliberately not used even though it is the production
    /// opener: it calls `NSApp.activate(ignoringOtherApps:)`, i.e. it takes focus away from
    /// whatever the developer is doing — which is precisely what this suite exists to avoid.
    private func makeEditor() throws -> EditorWindowController {
        let image = try makeFixtureImage(width: Self.fixtureWidth, height: Self.fixtureHeight)
        let controller = EditorWindowController(image: image)
        controller.window?.orderFront(nil)
        self.controller = controller
        return controller
    }

    /// The transient toast, found by type among the content view's subviews — `showHUD` adds it
    /// there. In XCUITest this needed an accessibility identifier to be reachable at all; in-process
    /// the view itself is.
    private func hud(in controller: EditorWindowController) -> HUDView? {
        controller.window?.contentView?.subviews.compactMap { $0 as? HUDView }.first
    }

    private func pngs(in folder: URL) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: nil
        )) ?? []
        return contents.filter { $0.pathExtension.lowercased() == "png" }
    }
}
