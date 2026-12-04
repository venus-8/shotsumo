import AppKit
import XCTest

/// End-to-end XCUITest suite for ShotSumo's annotation editor.
///
/// **Scope, since issue #157: only what needs a user acting on screen, or the real view hierarchy
/// driven by real UI events.** XCUITest is expensive in a way no test code can avoid — it drives
/// another process's UI, which macOS gates behind a system automation grant only a human can give,
/// and it takes over the keyboard and the mouse for the duration. So the suite is run on demand
/// (`make e2e`), never as routine verification. It holds six scenarios: the editor *appearing* on
/// screen at the right size, drawing with the *mouse*, three Preferences checks — two from issue
/// #190, one from issue #203 — that only make sense against the real `PreferencesView` behind a real
/// click, not against `SettingsStore` directly, and (added for issue #168) three checks that the
/// **Screenshot** menu's verbs actually dispatch through a real, key editor window rather than
/// through a direct method call — see that scenario's own doc comment for why nothing else in
/// either suite reaches that path. Everything that can be asserted without driving actual UI — the
/// export pipeline, the pasteboard, undo/redo, `SettingsStore` persistence, close-after-copy/save,
/// that a persisted `saveFormat` produces the matching file extension (#190), the last-used-tool/
/// colour/size memory itself (#203, `EditorStyleMemoryTests`), and the Screenshot menu's static
/// shape and enablement math with no window key (#168, `MainMenuTests`) — runs in-process in
/// `ShotSumoUnitTests` (`Sources/UnitTests/`, `make test`), where it needs no grant and steals no
/// input. Do not move anything back here that can be asserted without a person watching or without
/// clicking the real control.
///
/// Interactive screen capture and the Screen Recording TCC prompt are intentionally out of reach;
/// the suite opens the editor via the `--uitest-editor` launch-argument hook with a runtime-generated
/// fixture PNG.
///
/// **Issue #203's toolbar-restore half is deliberately not covered here.** "Pick a non-default tool
/// and colour from the real toolbar, close the editor, open a new one, see the toolbar come up on
/// that choice" would need a real click on the title-bar `NSToolbar`'s tool/colour/size buttons — and
/// `testDrawingToolsCreateAnnotations` below already documents why that never works under XCUITest:
/// "Title-bar toolbar buttons are not hit-testable under XCUITest." The only existing bridge for
/// selecting a tool without one, the `--uitest-cmd-file` `tool.*` commands
/// (`EditorWindowController.uitestSelectTool`), exists purely to set up a drag for that scenario —
/// it calls `canvas.currentTool`/`toolbar.setSelectedTool` directly and never runs through
/// `EditorToolbar`'s own `selectTool`/`selectColor`/`selectSize`, which is where issue #203's
/// recording lives. Routing it through there (or adding new bridge commands that do) would mean
/// growing the command bridge just to manufacture a scenario XCUITest cannot otherwise reach, which
/// is exactly what this file's own scope note above asks not to do. The restore logic itself —
/// `CanvasView`/`EditorToolbar` reading `SettingsStore` on open, and a toolbar tap recording into it
/// — is fully covered in-process by `EditorStyleMemoryTests`, including that a `CanvasView` and an
/// `EditorToolbar` built from the same stored values agree with each other.
final class ShotSumoUITests: XCTestCase {

    /// Pixel dimensions of the fixture PNG produced in `setUp`.
    ///
    /// Sized large enough that the editor window's content width comfortably holds the full
    /// title-bar toolbar (tools + colours + stroke + history + export). A 200×150 fixture made a
    /// ~100pt-wide window on a 2× display, which pushed every toolbar control into the overflow
    /// menu and left XCUITest with only the traffic-light buttons.
    private static let fixturePixelWidth = 1200
    private static let fixturePixelHeight = 800

    /// What the text-tool scenario types. Long enough that the field visibly outgrows its empty
    /// width, and plain ASCII so no input method gets involved.
    private static let captionText = "Breaks after login"

    /// Per-run scratch directory under the real `~/Downloads`, holding the two files the test host
    /// and the app under test share: the fixture PNG and the command file. Removed wholesale in
    /// `tearDownWithError`.
    ///
    /// One directory rather than two scattered ones because there is exactly one place both
    /// processes can reach. *Both* are sandboxed — the app by design, and the XCUITest runner
    /// because a UI-testing bundle inherits the app-under-test's entitlements (it has a container
    /// at `~/Library/Containers/app.shotsumo.uitests.xctrunner`). A sandboxed process cannot read
    /// another container, nor the user's `/var/folders/…` temp directory, so the runner's own
    /// `FileManager.default.temporaryDirectory` — where the fixture and command file used to live
    /// — is invisible to the app no matter what path it is handed. (The runner reads more widely
    /// than that only because Xcode injects a filesystem-wide read-only temporary exception into
    /// the runner's signature; the app under test has no such exception, and the direction that
    /// matters here is the app reading what the host wrote.) `~/Downloads` is the one
    /// location both reach without a user-driven `NSOpenPanel` grant, via
    /// `com.apple.security.files.downloads.read-write`, which both now carry (see
    /// `Resources/ShotSumoUITests.entitlements`).
    ///
    /// None of this applies to the unit suite: it runs *inside* the app, so there is no second
    /// container to bridge and it writes into the app's own temporary directory. That is the whole
    /// argument for the split — see issue #157.
    private var scratchURL: URL!
    /// Fixture PNG the app opens via `--uitest-editor`. Lives in `scratchURL`.
    private var fixtureURL: URL!
    /// Shared command file the app polls under `--uitest-cmd-file`. Lives in `scratchURL`.
    private var commandFileURL: URL!
    private var app: XCUIApplication!

    /// Set by `testFormatPickerPersistsAcrossRelaunch` the moment it clicks HEIC — the instant the
    /// real, persisted save format may have changed away from PNG. Checked by `tearDownWithError`
    /// so a failure anywhere in that test after that click still restores the shipping default.
    /// Cleared again once that test's own final click-back-to-PNG is confirmed, so a passing run
    /// does not pay for a redundant relaunch-and-reopen in teardown. `false` for every other test in
    /// this file, which is what keeps teardown from launching the app on their account at all.
    private var needsFormatRestore = false

    /// Same discipline as `needsFormatRestore` above, for
    /// `testRememberLastToolAndStyleToggleCanBeTurnedOff` — set the moment that test clicks the
    /// "Remember last tool and colour" toggle off, so `tearDownWithError` clicks it back on if the
    /// test does not confirm doing so itself (issue #203). The toggle ships ON by default
    /// (`SettingsStore.rememberLastToolAndStyle`'s doc comment), so ON is the shipping default to
    /// restore, same as PNG is for the format picker.
    private var needsRememberRestore = false

    // MARK: - Lifecycle

    override func setUpWithError() throws {
        continueAfterFailure = false
        scratchURL = try Self.makeScratchDirectory()
        fixtureURL = try Self.makeFixturePNG(in: scratchURL)
        commandFileURL = scratchURL.appendingPathComponent("command")
        try? FileManager.default.removeItem(at: commandFileURL)
    }

    override func tearDownWithError() throws {
        if needsFormatRestore {
            restoreShippingFormatIfNeeded()
        }
        if needsRememberRestore {
            restoreRememberToggleIfNeeded()
        }
        app?.terminate()
        app = nil
        // One removal covers both the fixture and the command file — they live inside the scratch
        // directory.
        if let scratchURL {
            try? FileManager.default.removeItem(at: scratchURL)
        }
        scratchURL = nil
        fixtureURL = nil
        commandFileURL = nil
    }

    /// Best-effort restore of the shipping PNG default, run from `tearDownWithError` when
    /// `needsFormatRestore` is set — i.e. only after `testFormatPickerPersistsAcrossRelaunch` has
    /// actually clicked HEIC and did not confirm clicking it back before the test ended (an
    /// assertion failure, a thrown error, or a timeout partway through). Relaunches the app if this
    /// test's own flow already quit it (`app` is `nil` or has already exited); reuses it otherwise.
    ///
    /// **Deliberately swallows its own failures.** This runs during teardown, often right after the
    /// test it is cleaning up after already failed. An `XCTAssert` in here would record a second,
    /// unrelated-looking failure against that same test and obscure the real one — so every step
    /// below is a plain guard that logs via `NSLog` and gives up rather than throwing. Non-fatal by
    /// design, exactly what `tearDownWithError` needs from anything it calls unconditionally.
    ///
    /// **What this guarantees:** as long as the XCUITest runner process itself stays alive long
    /// enough to reach `tearDownWithError` at all — true for an assertion failure, a thrown error,
    /// or a timeout inside the test body — the real `app.shotsumo` `saveFormat` preference is
    /// clicked back to PNG before that test's run is considered over. **What it still cannot
    /// cover:** a crash of the whole runner process (this method never runs), or the suite being
    /// killed from outside XCTest's own control flow, skips teardown entirely and leaves HEIC
    /// persisted as the machine's real auto-save format.
    private func restoreShippingFormatIfNeeded() {
        if app == nil || app.state == .notRunning {
            launchEditor()
        }
        guard editorWindow().waitForExistence(timeout: 5) else {
            NSLog("ShotSumoUITests: teardown could not restore PNG — editor window never appeared")
            return
        }
        openPreferences()
        let pngSegment = formatSegment("PNG")
        guard pngSegment.waitForExistence(timeout: 3) else {
            NSLog("ShotSumoUITests: teardown could not restore PNG — Format picker never appeared")
            return
        }
        if formatSegmentIsSelected("PNG") {
            return
        }
        pngSegment.click()
        let restored = waitUntil(timeout: 2) { self.formatSegmentIsSelected("PNG") }
        if !restored {
            NSLog("ShotSumoUITests: teardown clicked PNG but selection did not update — saveFormat may still be HEIC")
        }
    }

    /// Same shape as `restoreShippingFormatIfNeeded()` above, restoring the "Remember last tool and
    /// colour" toggle to ON (issue #203) instead of the Format picker to PNG. Same guarantees and the
    /// same gap: covers everything up to a crash of the whole runner process or the suite being
    /// killed from outside XCTest's own control flow.
    private func restoreRememberToggleIfNeeded() {
        if app == nil || app.state == .notRunning {
            launchEditor()
        }
        guard editorWindow().waitForExistence(timeout: 5) else {
            NSLog("ShotSumoUITests: teardown could not restore the remember toggle — editor window never appeared")
            return
        }
        openPreferences()
        let toggle = rememberToggle()
        guard toggle.waitForExistence(timeout: 3) else {
            NSLog("ShotSumoUITests: teardown could not restore the remember toggle — it never appeared")
            return
        }
        if toggleIsOn(toggle) {
            return
        }
        toggle.click()
        let restored = waitUntil(timeout: 2) { self.toggleIsOn(toggle) }
        if !restored {
            NSLog("ShotSumoUITests: teardown clicked the remember toggle but its value did not update — it may still be off")
        }
    }

    // MARK: - Scenario 1: editor opens with fixture

    func testEditorOpensWithFixtureImage() {
        launchEditor()
        let window = editorWindow()
        XCTAssertTrue(window.waitForExistence(timeout: 5), "Editor window should open for the fixture")
        let canvasElement = canvas()
        XCTAssertTrue(canvasElement.waitForExistence(timeout: 3), "Canvas should be present")
        XCTAssertEqual(annotationCount(), 0, "Fresh editor has no annotations")

        // Assert the CANVAS's frame, not the window's: the `--uitest-editor` hook widens the
        // window to a 960pt minimum (see AppDelegate.openEditorFromFixture) so the title-bar
        // toolbar stays reachable, which would make a window-frame == fixture-points assertion
        // fail by construction. The canvas itself stays the document view's true size: fixture
        // pixels divided by the capture screen's backing scale (see EditorWindowController.init).
        // The XCUITest runner shares the same physical displays as the app under test, so
        // `NSScreen.main`'s backing scale is a deterministic value to check against here — this
        // suite is documented as manual/on-demand (see class doc), run on a single known display,
        // not unattended CI across arbitrary/multi-scale screen configurations.
        let backingScale = NSScreen.main?.backingScaleFactor ?? 2.0
        let expectedWidth = CGFloat(Self.fixturePixelWidth) / backingScale
        let expectedHeight = CGFloat(Self.fixturePixelHeight) / backingScale
        let frame = canvasElement.frame
        XCTAssertEqual(
            frame.width, expectedWidth, accuracy: 1.0,
            "Canvas width should equal fixture pixel width / screen backing scale"
        )
        XCTAssertEqual(
            frame.height, expectedHeight, accuracy: 1.0,
            "Canvas height should equal fixture pixel height / screen backing scale"
        )
    }

    // MARK: - Scenario 2: drawing tools create annotations

    func testDrawingToolsCreateAnnotations() {
        launchEditor()
        XCTAssertTrue(editorWindow().waitForExistence(timeout: 5))

        let tools: [(command: String, name: String)] = [
            ("tool.rectangle", "rectangle"),
            ("tool.ellipse", "ellipse"),
            ("tool.arrow", "arrow"),
        ]

        for (index, tool) in tools.enumerated() {
            // Title-bar toolbar buttons are not hit-testable under XCUITest; drive tool selection
            // through the command-file bridge (same production path as the toolbar callbacks). The
            // *drag* is the part that has to be real, and is why this scenario stayed here.
            postUITestCommand(tool.command)
            dragOnCanvas(
                from: CGVector(dx: 0.15 + Double(index) * 0.05, dy: 0.20 + Double(index) * 0.05),
                to: CGVector(dx: 0.45 + Double(index) * 0.05, dy: 0.55 + Double(index) * 0.05)
            )
            waitForAnnotationCount(index + 1, timeout: 3)
            XCTAssertEqual(
                annotationCount(),
                index + 1,
                "\(tool.name) drag should commit annotation #\(index + 1)"
            )
        }
    }

    // MARK: - Scenario 3: Preferences — the format picker's choice survives a relaunch

    /// Regression coverage for issue #190. `ExporterFormatTests` (unit suite) already proves that a
    /// persisted `SettingsStore.saveFormat` produces a file with the matching extension — what it
    /// cannot prove is that clicking the real segmented control in the real `PreferencesView`
    /// *reaches* that persisted state rather than only updating the view's own local `@State`. A
    /// same-run check of the control's selection cannot tell those two apart either — it would still
    /// pass if the `.onChange` write-through were silently broken. So this test clicks HEIC, quits,
    /// relaunches, and reopens Preferences: a fresh `PreferencesView.init` seeds `saveFormat` from
    /// `SettingsStore.saveFormat`, i.e. from `UserDefaults.standard`, not from anything this process
    /// remembers, so seeing HEIC still selected with no click in the second launch is what closes
    /// the gap. HEIC over AVIF per issue #190: both are covered by the unit suite, and HEIC encodes
    /// several times faster, which matters in a suite that already takes over the machine.
    ///
    /// Does not touch a save destination or the filesystem at all — deliberately. A full
    /// capture-→-save-→-assert-the-extension-on-disk flow would need either reintroducing the
    /// `--uitest-output-folder` launch hook issue #157 removed on purpose (`SettingsStore`'s
    /// `outputFolder` doc comment), or driving the sandboxed `NSOpenPanel` chooser
    /// (`OutputFolderPicker`) blind — and if a real auto-save folder is already configured on the
    /// machine this runs on, `saveCapture` would silently write a real-looking file into it with no
    /// panel to intercept at all. Neither is safe to ship unverified; see the PR description for the
    /// full reasoning.
    ///
    /// PNG is, and must stay, the shipping default (`SettingsStore.saveFormat`'s doc comment, as of
    /// issue #344). This test picks HEIC and clicks back to PNG as its last step on the success path.
    /// There is no in-process hook this test can use to snapshot/restore `UserDefaults.standard` the
    /// way the unit suite does — it runs in a separate, separately-sandboxed process from the app
    /// under test — so a real click is the only way back, and `tearDownWithError` (via
    /// `restoreShippingFormatIfNeeded()`, guarded by `needsFormatRestore`) repeats that click on any
    /// failure or thrown error in between, relaunching the app if this test's own flow already quit
    /// it. **What that teardown guarantees:** PNG gets clicked back as long as the XCUITest runner
    /// process itself stays alive to reach `tearDownWithError` at all. **What it still cannot
    /// cover:** a crash of the whole runner process, or the suite being killed from outside XCTest's
    /// own control flow, skips teardown entirely and leaves HEIC persisted as the machine's real
    /// auto-save format.
    func testFormatPickerPersistsAcrossRelaunch() {
        launchEditor()
        XCTAssertTrue(editorWindow().waitForExistence(timeout: 5))
        openPreferences()

        let heicSegment = formatSegment("HEIC")
        XCTAssertTrue(heicSegment.waitForExistence(timeout: 3), "HEIC segment should be present")
        heicSegment.click()
        // The real, persisted save format may have changed the instant this click landed — from
        // here on, tearDownWithError must click it back to PNG if this test does not get there
        // itself. Set before the assertion below, not after: an assertion failure aborts the test
        // immediately (continueAfterFailure = false), and the click already happened by then.
        needsFormatRestore = true
        let selectedNow = waitUntil(timeout: 2) { self.formatSegmentIsSelected("HEIC") }
        XCTAssertTrue(selectedNow, "Clicking HEIC should select it immediately")

        app.terminate()

        launchEditor()
        XCTAssertTrue(editorWindow().waitForExistence(timeout: 5))
        openPreferences()

        let heicAfterRelaunch = formatSegment("HEIC")
        XCTAssertTrue(
            heicAfterRelaunch.waitForExistence(timeout: 3),
            "HEIC segment should be present after relaunch"
        )
        XCTAssertTrue(
            formatSegmentIsSelected("HEIC"),
            "HEIC should still be selected after a relaunch — proves the pick reached SettingsStore, not just the picker's own @State"
        )

        // Restore the shipping default so this run does not leave the real auto-save preference
        // changed to HEIC — see the class doc above.
        let pngSegment = formatSegment("PNG")
        XCTAssertTrue(pngSegment.waitForExistence(timeout: 3), "PNG segment should be present")
        pngSegment.click()
        let restored = waitUntil(timeout: 2) { self.formatSegmentIsSelected("PNG") }
        XCTAssertTrue(restored, "Should be able to click back to PNG")
        // Confirmed restored on this test's own success path — tearDownWithError does not need to
        // relaunch the app and repeat the click on our account.
        needsFormatRestore = false
    }


    // MARK: - Scenario 5: the text tool — typing into the on-canvas field

    /// Issue #210. The unit suite proves the field's *drawing* is the committed caption's — the
    /// halo under the ink, the same rim, the same width — by rendering both and counting pixels.
    /// What it cannot do is press keys: `CanvasTextEditorTests` reaches the field through
    /// `insertText`, which is the API a keystroke ends at rather than the keystroke itself.
    ///
    /// So this is the half only a person at the keyboard can otherwise check: a click with the
    /// text tool puts a field on the canvas, real typing goes into it and makes it grow, and ⌘↩
    /// turns what was typed into an annotation that outlives the field.
    func testTypingACaptionOnTheCanvasCommitsIt() {
        launchEditor()
        XCTAssertTrue(editorWindow().waitForExistence(timeout: 5))
        postUITestCommand("tool.text")

        let canvasElement = canvas()
        XCTAssertTrue(canvasElement.waitForExistence(timeout: 3), "Canvas must exist before clicking")
        // A click, not a drag: the text tool is the one tool a drag does not draw with, and a click
        // is what opens a field (see `CanvasView.endTextInteraction`).
        canvasElement.coordinate(withNormalizedOffset: CGVector(dx: 0.20, dy: 0.30)).click()

        let field = textField()
        XCTAssertTrue(field.waitForExistence(timeout: 3),
                      "A click with the text tool should put an editing field on the canvas")
        let emptyWidth = field.frame.width

        app.typeText(Self.captionText)
        XCTAssertTrue(
            waitUntil(timeout: 3) { field.frame.width > emptyWidth + 20 },
            "The field should grow with what is typed, not stay at its empty width "
            + "(\(field.frame.width) vs \(emptyWidth))"
        )
        XCTAssertEqual(field.value as? String, Self.captionText,
                       "…and hold exactly what was typed")

        // ⌘↩ is the caption's own commit key; plain ↩ is a line break (`CanvasView`'s key handling).
        //
        // `.return`, never `.enter` — measured 2026-09-04 by logging every event that reached
        // `EditorWindow.performKeyEquivalent`. `XCUIKeyboardKey.enter` synthesizes hardware key
        // code **52**, which no Apple keyboard emits: Return is 36 and the keypad's Enter is 76,
        // which are the two `CanvasView.ANSIKey` matches on, so the chord landed in the field as a
        // plain character and the caption was never committed. `.return` arrives as 36 with
        // `.command` set, i.e. the event a person actually produces.
        app.typeKey(.return, modifierFlags: .command)
        waitForAnnotationCount(1, timeout: 3)
        XCTAssertTrue(waitUntil(timeout: 3) { !field.exists },
                      "The field goes away once the caption is committed")
    }

    /// A caption typed and then emptied is a *deletion*, not a blank annotation — the only route
    /// there is, and the one a user finds by accident first. Worth a real keyboard: it is ⌫ held
    /// down over a field that is already on the canvas, which no in-process test presses.
    func testEmptyingACaptionRemovesIt() {
        launchEditor()
        XCTAssertTrue(editorWindow().waitForExistence(timeout: 5))
        postUITestCommand("tool.text")

        let canvasElement = canvas()
        XCTAssertTrue(canvasElement.waitForExistence(timeout: 3))
        let spot = CGVector(dx: 0.20, dy: 0.30)
        canvasElement.coordinate(withNormalizedOffset: spot).click()
        XCTAssertTrue(textField().waitForExistence(timeout: 3))
        app.typeText("Temporary")
        app.typeKey(.return, modifierFlags: .command)
        waitForAnnotationCount(1, timeout: 3)

        // Click the caption to re-open it, select everything, delete, commit.
        canvasElement.coordinate(withNormalizedOffset: spot).click()
        let reopened = textField()
        XCTAssertTrue(reopened.waitForExistence(timeout: 3),
                      "Clicking a committed caption with the text tool re-opens it")
        app.typeKey("a", modifierFlags: .command)
        app.typeKey(.delete, modifierFlags: [])
        app.typeKey(.return, modifierFlags: .command)
        waitForAnnotationCount(0, timeout: 3)
    }

    // MARK: - Scenario 4: Preferences — the About section is present and the version row copies

    /// The six outbound About links (issue #163) exist and are hittable. Click is deliberately never
    /// sent to any of them: every one opens a browser, and a test that launches Safari mid-run is
    /// worse than no test at all (issue #190's explicit scope note). The version row is the one
    /// About control this test does click, because what it does is purely local — copy the build
    /// string to the pasteboard — and it carries no `accessibilityIdentifier` of its own (issue #190
    /// keeps app-code changes to the Format row only), so it is found by the one thing that
    /// distinguishes it from every other control in the window: its label starts with "ShotSumo ".
    ///
    /// The editor's empty-canvas backdrop (#175) is explicitly out of scope for this suite: a
    /// checkerboard of alternating tile shades is not assertable through XCUITest without pixel
    /// comparison, which is flaky for no benefit.
    func testAboutSectionIsPresentAndVersionRowCopies() {
        launchEditor()
        XCTAssertTrue(editorWindow().waitForExistence(timeout: 5))
        openPreferences()

        let aboutIDs = [
            "prefs.about.website", "prefs.about.whatsNew",
            "prefs.about.feedback", "prefs.about.support", "prefs.about.privacy", "prefs.about.terms",
        ]
        let links = aboutIDs.map { aboutElement($0) }
        for (id, link) in zip(aboutIDs, links) {
            XCTAssertTrue(link.waitForExistence(timeout: 3), "\(id) should be present")
        }

        let versionButton = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'ShotSumo '")
        ).firstMatch
        XCTAssertTrue(versionButton.waitForExistence(timeout: 3), "Version row should be present")

        // Scroll once, on whichever of these elements sits deepest in the footer right now —
        // scrolling that one into view necessarily brings everything above it into view too,
        // since the ScrollView moves its whole content together. The deepest element is found at
        // runtime rather than assumed, because the exact stacking order of the version row
        // relative to the six legal links was not part of what the investigation measured — see
        // `scrollIntoView`'s doc comment for what was measured about the ScrollView itself.
        let deepest = (links + [versionButton]).max(by: { $0.frame.maxY < $1.frame.maxY }) ?? versionButton
        guard let prefsWindow = preferencesWindow() else {
            XCTFail("Could not locate the Preferences window to scroll the About footer into view")
            return
        }
        let scrollView = prefsWindow.scrollViews.firstMatch
        let scrolled = scrollIntoView(deepest)
        XCTAssertTrue(
            scrolled,
            "Could not scroll the About footer into view — target frame=\(deepest.frame), " +
                "scroll view frame=\(scrollView.frame)"
        )

        for (id, link) in zip(aboutIDs, links) {
            XCTAssertTrue(link.isHittable, "\(id) should be hittable")
        }
        XCTAssertTrue(versionButton.isHittable, "Version row should be hittable")

        let savedPasteboard = capturePasteboard()
        versionButton.click()

        let copied = waitUntil(timeout: 2) {
            (NSPasteboard.general.string(forType: .string) ?? "").hasPrefix("ShotSumo ")
        }
        XCTAssertTrue(copied, "Clicking the version row should put the build string on the pasteboard")
        let value = NSPasteboard.general.string(forType: .string) ?? ""
        XCTAssertTrue(
            value.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) != nil,
            "Copied string should contain a version-looking number: \(value)"
        )

        restorePasteboard(savedPasteboard)
    }

    // MARK: - Scenario 5: Preferences — the "Remember last tool and colour" toggle

    /// The toggle behind issue #203 ships ON, can be turned off through the real `PreferencesView`
    /// control, and can be turned back on — the same "does the real click reach `SettingsStore`"
    /// question `testFormatPickerPersistsAcrossRelaunch` asks of the Format picker, without needing
    /// a relaunch: `SettingsStore.rememberLastToolAndStyle`'s own getter already treats "ON" as both
    /// "the key was just written true" and "the key was never written at all", so this test only
    /// needs to prove the click can move it away from ON and back, not that it survives a restart.
    ///
    /// **Restore discipline matches `testFormatPickerPersistsAcrossRelaunch`.** This flips a real,
    /// persisted preference on the machine running the suite — `needsRememberRestore` (checked by
    /// `tearDownWithError` via `restoreRememberToggleIfNeeded()`) guarantees the toggle is clicked
    /// back on before the run is considered over, as long as the runner process itself stays alive
    /// to reach teardown at all.
    ///
    /// **Unverified control lookup.** `rememberToggle()`/`toggleIsOn(_:)` below follow the same
    /// defensive, multi-role pattern `formatSegment`/`formatSegmentIsSelected` use, but — unlike
    /// those, which carry a measured note from an actual run (issue #190 investigation) — nobody has
    /// run this test yet (this suite is written-not-run per its owning task; `make e2e` is only ever
    /// run on the owner's explicit request). If the toggle's `AXRole`/`value` shape differs from what
    /// `toggleIsOn(_:)` assumes, the first assertion below is where that will show up.
    func testRememberLastToolAndStyleToggleCanBeTurnedOff() {
        launchEditor()
        XCTAssertTrue(editorWindow().waitForExistence(timeout: 5))
        openPreferences()

        let toggle = rememberToggle()
        XCTAssertTrue(toggle.waitForExistence(timeout: 3), "Remember toggle should be present")
        XCTAssertTrue(toggleIsOn(toggle), "Remember last tool and colour ships ON by default")

        toggle.click()
        // The real, persisted preference may have changed the instant this click landed — from here
        // on, tearDownWithError must click it back on if this test does not get there itself. Set
        // before the assertion below, not after: an assertion failure aborts the test immediately
        // (continueAfterFailure = false), and the click already happened by then.
        needsRememberRestore = true
        let turnedOff = waitUntil(timeout: 2) { !self.toggleIsOn(toggle) }
        XCTAssertTrue(turnedOff, "Clicking the toggle should turn it off")

        toggle.click()
        let turnedBackOn = waitUntil(timeout: 2) { self.toggleIsOn(toggle) }
        XCTAssertTrue(turnedBackOn, "Should be able to click the toggle back on")
        // Confirmed restored on this test's own success path — tearDownWithError does not need to
        // relaunch the app and repeat the click on our account.
        needsRememberRestore = false
    }

    // MARK: - Scenario 6: Screenshot menu — dispatch through a real key window (issue #168)

    /// **Why this scenario exists at all.** `MainMenuTests` (unit suite) proves the Screenshot
    /// menu's *shape* — titles, key equivalents, the `EditorCommandAvailability` math — but its own
    /// doc comment says outright that it "never makes a window key", and every unit test that
    /// exercises Undo/Redo/Copy calls `EditorWindowController.undoAnnotation(_:)` /
    /// `redoAnnotation(_:)` / `copyCapture(_:)` directly rather than through a keystroke. What none
    /// of that reaches is `EditorCommandState.refresh()`, which only recomputes from a *real*
    /// `NSApp.keyWindow`, or the live keystroke itself: `⌘Z` / `⇧⌘Z` / `⌘C` are each claimed by one
    /// of two independent routes racing each other — `CanvasView.handleEditorKeyEquivalent` at the
    /// view level, or the SwiftUI menu item's own key equivalent through
    /// `NSApp.sendAction(_:to:nil,from:)` — documented in `EditorCommands.swift`'s own comment on
    /// that race. `⌘W` (Close) has only the second route; `CanvasView` never claims it. Both routes
    /// land on the same `EditorWindowController` methods, so a passing test here does not say which
    /// route fired — only that whichever one did, actually worked, with a real key window, which
    /// nothing else in either suite checks.
    ///
    /// **What is deliberately not here.** `⌘S` (Save) is excluded for the same reason
    /// `testFormatPickerPersistsAcrossRelaunch`'s doc comment gives for not touching a save
    /// destination at all: a real auto-save folder already configured on the machine this runs on
    /// would write a real-looking file with no panel to intercept. And a second, independently
    /// opened editor window — to prove Undo dispatches to the *key* window rather than
    /// `AppController.shared.frontEditor` (the most recently *opened* one, per `EditorMenuItem`'s
    /// own comment) — is out of reach of the current `--uitest-editor`/`--uitest-cmd-file` bridge,
    /// which only ever opens one window per launch; a multi-window Undo case is a manual check.
    ///
    /// **Written but never executed** (see class doc — `make e2e` is owner-run only). These reuse
    /// the same `dragOnCanvas`/`postUITestCommand` helpers `testDrawingToolsCreateAnnotations`
    /// already exercises, so the parts most likely to need a first-run correction are the same as
    /// that test's, not anything new here.

    func testCommandZUndoesAndCommandShiftZRedoesThroughARealKeyWindow() {
        launchEditor()
        XCTAssertTrue(editorWindow().waitForExistence(timeout: 5))

        postUITestCommand("tool.rectangle")
        dragOnCanvas(from: CGVector(dx: 0.2, dy: 0.2), to: CGVector(dx: 0.5, dy: 0.5))
        waitForAnnotationCount(1, timeout: 3)

        app.typeKey("z", modifierFlags: .command)
        waitForAnnotationCount(0, timeout: 3)

        app.typeKey("z", modifierFlags: [.command, .shift])
        waitForAnnotationCount(1, timeout: 3)
    }

    /// `SettingsStore.closeEditorAfterCopy` ships ON, so the real, shipping behaviour is that the
    /// editor window closes as part of this — not worked around, asserted through: this test never
    /// checks the window afterward, only the pasteboard.
    func testCommandCCopiesThroughARealKeyWindow() {
        launchEditor()
        XCTAssertTrue(editorWindow().waitForExistence(timeout: 5))

        let savedPasteboard = capturePasteboard()
        NSPasteboard.general.clearContents()

        app.typeKey("c", modifierFlags: .command)

        let copied = waitUntil(timeout: 3) { NSPasteboard.general.data(forType: .png) != nil }
        XCTAssertTrue(
            copied,
            "A real ⌘C with the editor window key should put PNG data on the general pasteboard"
        )

        restorePasteboard(savedPasteboard)
    }

    /// Close is the one Screenshot-menu verb no unit test touches at all: `EditorMenuItem`'s
    /// `.anyKeyWindow` enablement and `NSWindow.performClose(_:)` both need a real key window to
    /// mean anything, and `CanvasView.handleEditorKeyEquivalent` does not claim `w` — this chord has
    /// only the one route, through the menu item.
    func testCommandWClosesTheKeyEditorWindow() {
        launchEditor()
        let window = editorWindow()
        XCTAssertTrue(window.waitForExistence(timeout: 5))

        app.typeKey("w", modifierFlags: .command)

        XCTAssertTrue(
            waitUntil(timeout: 3) { !window.exists },
            "A real ⌘W with the editor window key should close it"
        )
    }

    // MARK: - Launch helpers

    /// Launches ShotSumo with the two hooks every scenario in this file needs: the fixture editor
    /// (a window to make the app `.regular` and give it a main menu — see `openPreferences()`) and
    /// the command-file bridge that selects a tool.
    private func launchEditor() {
        app = XCUIApplication()
        app.launchArguments = [
            "--uitest-editor", fixtureURL.path,
            "--uitest-cmd-file", commandFileURL.path,
        ]
        app.launch()
    }

    // MARK: - Query helpers

    private func editorWindow() -> XCUIElement {
        app.windows["ShotSumo"]
    }

    private func canvas() -> XCUIElement {
        // Canvas is advertised as an image role with identifier editor.canvas.
        let asImage = app.images["editor.canvas"]
        if asImage.exists { return asImage }
        let asOther = app.otherElements["editor.canvas"]
        if asOther.exists { return asOther }
        return app.descendants(matching: .any)["editor.canvas"]
    }

    /// The on-canvas editing field (`CanvasTextEditor`'s `editor.text.field` identifier). Same
    /// defensive multi-role fallback as `canvas()` above — an `NSTextView` inside a document view
    /// is not guaranteed to surface as `.textViews` on every SDK.
    private func textField() -> XCUIElement {
        let asTextView = app.textViews["editor.text.field"]
        if asTextView.exists { return asTextView }
        let asTextArea = app.textFields["editor.text.field"]
        if asTextArea.exists { return asTextArea }
        return app.descendants(matching: .any)["editor.text.field"]
    }

    // MARK: - Preferences helpers

    /// Opens Preferences via the production ⌘, shortcut — the same path a real user takes, and
    /// reliable specifically because it is a standard macOS key equivalent resolved through the app's
    /// main menu rather than a hit-tested click on menu-bar-extra chrome (which the rest of this file
    /// documents as out of reach for an `LSUIElement` app). Requires a real window to already be
    /// key: `.accessory` activation has no main menu at all (`ActivationPolicy`), so nothing would
    /// answer this key equivalent on a bare, status-item-only launch — every caller opens the editor
    /// via `launchEditor()` first for exactly this reason.
    private func openPreferences() {
        app.typeKey(",", modifierFlags: .command)
    }

    /// The Format row's segmented control (`PreferencesView`'s `prefs.saveFormat`
    /// `accessibilityIdentifier`). Same defensive multi-role fallback as `canvas()` above: a SwiftUI
    /// segmented `Picker` is not guaranteed to surface as `.segmentedControls` on every SDK.
    private func formatPicker() -> XCUIElement {
        let asControl = app.segmentedControls["prefs.saveFormat"]
        if asControl.exists { return asControl }
        let asOther = app.otherElements["prefs.saveFormat"]
        if asOther.exists { return asOther }
        return app.descendants(matching: .any)["prefs.saveFormat"]
    }

    /// One segment of the Format picker, by its visible label ("PNG" / "AVIF" / "HEIC" —
    /// `SettingsStore.ImageFormat.displayName`). `.isSelected` is the standard XCUITest signal for a
    /// segmented/tab-style control's current choice.
    ///
    /// **Labels.** `PreferencesView` appends `" 🔒"` when a format is locked. The default build
    /// leaves `PAID_SURFACE` unset (issue #385), so the labels are the bare names and this matcher
    /// does not need the test bypass. On a build that sets the flag, the `--uitest-` launch
    /// arguments set `AccessGate.isBypassedForTesting`, which keeps the suffix off. Without that
    /// bypass the matcher does not find `"AVIF"` / `"HEIC"`.
    private func formatSegment(_ label: String) -> XCUIElement {
        let picker = formatPicker()
        let asButton = picker.buttons[label]
        if asButton.exists { return asButton }
        return picker.descendants(matching: .any)[label]
    }

    /// Whether the Format picker's segment for `label` ("PNG" / "AVIF" / "HEIC") is the one
    /// currently selected. `XCUIElement.isSelected` cannot answer this — do not use it here.
    ///
    /// Measured directly against a real Preferences window (issue #190 investigation,
    /// 2026-09-02): a SwiftUI `.pickerStyle(.segmented)` `Picker` does not surface here the way
    /// its name suggests. `app.segmentedControls["prefs.saveFormat"]` and
    /// `app.otherElements["prefs.saveFormat"]` both fail to resolve it; `formatPicker()` only ever
    /// finds it through its final `descendants(matching: .any)` fallback, where it reports as
    /// `elementType=11`. Each segment resolves as `elementType=10` — `.radioButton`, not
    /// `.button` or a segmented-control cell — and `isSelected` is simply not reported for that
    /// role: across a run that clicked HEIC, then PNG, then back, every segment's `isSelected`
    /// read `false` at every step, selected or not. The actual selection lives in the segment's
    /// own `value`: `Optional(1)` for the selected segment and `Optional(0)` for the others,
    /// confirmed at each of those steps. `XCUIElement.value` is typed `Any?`, and the dump did
    /// not pin down its underlying Swift type, so this tries the numeric interpretation first
    /// (which also covers `Bool`, since Objective-C bridges `Bool` to `NSNumber`) and falls back
    /// to a plain string comparison — robust to `Int`, `Bool`, or `NSNumber` alike.
    private func formatSegmentIsSelected(_ label: String) -> Bool {
        guard let value = formatSegment(label).value else { return false }
        if let number = value as? NSNumber {
            return number.intValue == 1
        }
        return String(describing: value) == "1"
    }

    /// The "Remember last tool and colour" row's switch (`PreferencesView`'s
    /// `prefs.rememberLastToolAndStyle` `accessibilityIdentifier`, issue #203). Same defensive
    /// multi-role fallback as `formatPicker()`/`aboutElement()` above: a SwiftUI `Toggle` with
    /// `.toggleStyle(.switch)` is not guaranteed to surface under one specific XCUITest role.
    private func rememberToggle() -> XCUIElement {
        let asSwitch = app.switches["prefs.rememberLastToolAndStyle"]
        if asSwitch.exists { return asSwitch }
        let asCheckBox = app.checkBoxes["prefs.rememberLastToolAndStyle"]
        if asCheckBox.exists { return asCheckBox }
        let asOther = app.otherElements["prefs.rememberLastToolAndStyle"]
        if asOther.exists { return asOther }
        return app.descendants(matching: .any)["prefs.rememberLastToolAndStyle"]
    }

    /// Whether the remember toggle currently reads as ON. Same numeric-then-string fallback as
    /// `formatSegmentIsSelected(_:)` above, for the same reason: `XCUIElement.value` for a
    /// switch-style control is typed `Any?` and has not been measured against a real run for this
    /// control specifically (see the test's own doc comment) — this tries the interpretation that
    /// worked for the Format picker's segments first, on the theory that AppKit surfaces its control
    /// values consistently, and falls back to a plain string comparison.
    private func toggleIsOn(_ toggle: XCUIElement) -> Bool {
        guard let value = toggle.value else { return false }
        if let number = value as? NSNumber {
            return number.intValue == 1
        }
        return String(describing: value) == "1"
    }

    /// The Preferences window, found by its stable AX identifier rather than its title string —
    /// titles drift with copy changes, this does not. Measured on macOS 26 (issue #190
    /// investigation, 2026-09-02): `identifier: 'com_apple_SwiftUI_Settings_window'`,
    /// `title: 'ShotSumo Settings'`.
    private func preferencesWindow() -> XCUIElement? {
        let window = app.windows["com_apple_SwiftUI_Settings_window"]
        return window.exists ? window : nil
    }

    /// Scrolls `element` into the Preferences window's `ScrollView` viewport, retrying up to
    /// `attempts` times, and reports whether it ended up hittable.
    ///
    /// Measured on macOS 26 (issue #190 investigation, 2026-09-02): `PreferencesView`'s `Form`
    /// lives inside a `ScrollView` whose own frame (`{{1050, 497}, {460, 418}}`, at the window's
    /// saved 450-point height) is shorter than its content. The About footer's links sat roughly
    /// 270-320 points below the bottom of that viewport (y≈1186-1238 against a viewport bottom at
    /// y≈915) — every one of them `exists` and `isEnabled` but is not `isHittable` until scrolled
    /// to. (The Format picker, at y≈823, sits inside the viewport, which is why the other
    /// Preferences test never needed this.) So the footer is not broken — it is simply below the
    /// fold at this window's default height.
    ///
    /// `XCUIElement.scroll(byDeltaX:deltaY:)`'s sign convention for "move content toward the
    /// viewport" is not documented, so this does not assume it: it guesses a direction, takes one
    /// step, and flips the sign if the distance between the target and the viewport's centre did
    /// not shrink. That makes the helper correct even if a future SDK inverts the convention, at
    /// the cost of at most one wasted step. The guess itself was measured on macOS 26 (2026-09-04):
    /// a *negative* `deltaY` is what lifts content that sits below the viewport into it, and one
    /// unit of delta moves the content exactly one point.
    ///
    /// The step size and attempt count are what they are because the footer moved further below
    /// the fold than the 2026-09-02 measurement above: with `PAID_SURFACE` on, `proFooterRow` sits
    /// above the version string and pushes the whole block down, and the original 12 steps of 40
    /// points ran out 58 points short of the deepest row. Sized for the whole content height now,
    /// rather than for the exact distance measured on one build.
    private func scrollIntoView(_ element: XCUIElement, attempts: Int = 20) -> Bool {
        guard let prefsWindow = preferencesWindow() else { return element.isHittable }
        let scrollView = prefsWindow.scrollViews.firstMatch
        guard scrollView.waitForExistence(timeout: 2) else { return element.isHittable }
        if element.isHittable { return true }

        var deltaSign: CGFloat = element.frame.midY > scrollView.frame.midY ? -1 : 1
        var previousDistance = abs(element.frame.midY - scrollView.frame.midY)

        for _ in 0..<attempts {
            scrollView.scroll(byDeltaX: 0, deltaY: 120 * deltaSign)
            if element.isHittable { return true }
            let distance = abs(element.frame.midY - scrollView.frame.midY)
            if distance >= previousDistance {
                // Did not get closer — either our guessed sign was backwards, or we overshot past
                // the target. Either way, try the other direction next.
                deltaSign *= -1
            }
            previousDistance = distance
        }
        return element.isHittable
    }

    /// One row of the About footer (`PreferencesView.aboutLink`'s `prefs.about.*`
    /// `accessibilityIdentifier`). Defensive across roles for the same reason as `formatPicker()`
    /// above: a SwiftUI `Link` is not guaranteed to surface as `.links` on every SDK.
    private func aboutElement(_ id: String) -> XCUIElement {
        let asLink = app.links[id]
        if asLink.exists { return asLink }
        let asStaticText = app.staticTexts[id]
        if asStaticText.exists { return asStaticText }
        let asButton = app.buttons[id]
        if asButton.exists { return asButton }
        return app.descendants(matching: .any)[id]
    }

    // MARK: - Pasteboard save/restore

    /// Snapshot of the real general pasteboard, taken before a test clicks something that copies and
    /// written back afterwards — the owner's actual clipboard must survive a suite run. Mirrors
    /// `PasteboardSnapshot` in `Sources/UnitTests/TestSupport.swift`; duplicated in full rather than
    /// shared because the unit and UI test bundles are separate compilation units with no shared
    /// target. `NSPasteboard.general` is the system clipboard, not sandboxed per-app, so this test
    /// process can read and restore it directly even though — unlike the unit suite — it cannot see
    /// the app-under-test's `UserDefaults` at all (see `testFormatPickerPersistsAcrossRelaunch`).
    private func capturePasteboard() -> [[NSPasteboard.PasteboardType: Data]] {
        NSPasteboard.general.pasteboardItems?.map { item in
            var typed: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    typed[type] = data
                }
            }
            return typed
        } ?? []
    }

    /// An empty snapshot means the clipboard was already empty, and restore is then skipped rather
    /// than forcing a clear — leaving the pasteboard as-is is closer to "untouched" than emptying it
    /// (same discipline as the unit suite's `PasteboardSnapshot.restore()`).
    private func restorePasteboard(_ items: [[NSPasteboard.PasteboardType: Data]]) {
        guard !items.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(items.map { typed -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in typed {
                item.setData(data, forType: type)
            }
            return item
        })
    }

    /// Writes a one-line command for the app's `--uitest-cmd-file` poller to consume.
    /// The app understands `undo`, `redo`, `copy`, `save` and `tool.rectangle` / `tool.ellipse` /
    /// `tool.arrow`; this suite only needs the three `tool.*` ones now that the export and history
    /// scenarios live in `ShotSumoUnitTests`.
    private func postUITestCommand(_ command: String, file: StaticString = #filePath, line: UInt = #line) {
        // Atomic write so the app never reads a partial line.
        let data = Data((command + "\n").utf8)
        // Write via Data API (createFile can no-op if an empty file already exists).
        do {
            try data.write(to: commandFileURL, options: .atomic)
        } catch {
            XCTFail("Failed to write UITest command '\(command)': \(error)", file: file, line: line)
            return
        }
        // Wait until the app has consumed the file (poller deletes it).
        let consumed = waitUntil(timeout: 3.0) {
            !FileManager.default.fileExists(atPath: self.commandFileURL.path)
        }
        XCTAssertTrue(consumed, "App did not consume command file for '\(command)' at \(commandFileURL.path)", file: file, line: line)
        // Belt-and-suspenders slack on top of the condition waits every caller performs next
        // (waitForAnnotationCount) — not itself a synchronization signal. No assertion in this
        // suite relies on this pump alone.
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    }

    private func annotationCount() -> Int {
        let value = canvas().value as? String
        return Int(value ?? "") ?? -1
    }

    private func waitForAnnotationCount(_ expected: Int, timeout: TimeInterval) {
        let ok = waitUntil(timeout: timeout) { self.annotationCount() == expected }
        XCTAssertTrue(ok, "Expected annotation count \(expected), got \(annotationCount())")
    }

    private func dragOnCanvas(from: CGVector, to: CGVector) {
        let c = canvas()
        XCTAssertTrue(c.waitForExistence(timeout: 3), "Canvas must exist before drag")
        // Click first so the canvas is first responder for any subsequent key events.
        c.click()
        let start = c.coordinate(withNormalizedOffset: from)
        let end = c.coordinate(withNormalizedOffset: to)
        // Mouse drag, not `press(forDuration:thenDragTo:)`. That call is the touch-press API.
        // In the headless guest it delivered no left-mouse events at all: the only down/up in
        // the trace was this center `click()` (window (600, 400), zero dragged events, image
        // distance 0) while the drag's own screen points were 360pt apart on the 1200×800
        // canvas. A rectangle does not place on a click, so the count stayed 0. Measured
        // 2026-11-29, issue #388. `click(forDuration:thenDragTo:)` is the mouse drag; the canvas
        // commits it once travel is ≥ `CanvasView.dragThreshold` (2 image pixels). A
        // 0.3-normalized span on this fixture is far past that.
        start.click(forDuration: 0.05, thenDragTo: end)
    }

    // MARK: - Wait / fixture

    private func waitUntil(timeout: TimeInterval, poll: TimeInterval = 0.05, _ condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(poll))
        }
        return condition()
    }

    /// Creates this run's scratch directory (see `scratchURL`).
    ///
    /// `.downloadsDirectory` resolves to `<container>/Data/Downloads` for a sandboxed process,
    /// which is a symlink to the real `~/Downloads` — the two names are the same directory, and
    /// following the symlink is precisely what the downloads entitlement permits. It is resolved
    /// here anyway so the path handed to the app under test, and quoted in any failure message,
    /// is the real one rather than one that walks through the runner's container.
    private static func makeScratchDirectory() throws -> URL {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
            .resolvingSymlinksInPath()
        let url = downloads.appendingPathComponent(
            "shotsumo-e2e-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Solid-fill `fixturePixelWidth` × `fixturePixelHeight` PNG, written under a fixed name in
    /// `directory` — this run's scratch directory, the one place the app under test can read it
    /// from (see `scratchURL`).
    private static func makeFixturePNG(in directory: URL) throws -> URL {
        let width = fixturePixelWidth
        let height = fixturePixelHeight
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw NSError(domain: "ShotSumoUITests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to allocate fixture bitmap",
            ])
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()

        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "ShotSumoUITests", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Failed to encode fixture PNG",
            ])
        }
        let url = directory.appendingPathComponent("fixture.png")
        try data.write(to: url, options: .atomic)
        return url
    }
}
