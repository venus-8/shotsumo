import CoreGraphics
import XCTest

@testable import ShotSumo

/// `SettingsStore` persistence and its missing-key defaults.
///
/// Moved out of XCUITest (issue #157). The UI suite asserted this by opening Preferences, clicking
/// the toggle, terminating the app and relaunching it. Everything in that except the relaunch was
/// scaffolding: what the test actually cared about is that `SettingsStore`'s setter writes to the
/// app's persistent preference domain under the documented key, and that its getter reads a missing
/// key as ON rather than as `false`.
///
/// **What in-process testing does not cover, stated plainly:** a real process relaunch. These tests
/// assert the value reaches `UserDefaults.standard`, which is the app's on-disk preference plist —
/// they do not re-exec the app to prove it is still there afterwards. That gap is deliberate: an
/// XCUITest relaunch cost an automation grant and a hijacked keyboard to verify a guarantee
/// `UserDefaults` itself provides.
///
/// The key strings are spelled out here rather than read from `SettingsStore`, whose key constants
/// are `private`. That is not a workaround, it is the point: the on-disk name **is** the persistence
/// contract, and hardcoding it means renaming a key in `SettingsStore` without a migration fails
/// here instead of silently resetting a user's preference on the next release.
final class SettingsStoreTests: XCTestCase {
    private static let closeEditorAfterCopyKey = "closeEditorAfterCopy"
    private static let closeEditorAfterSaveKey = "closeEditorAfterSave"
    private static let revealInFinderAfterSaveKey = "revealInFinderAfterSave"
    private static let spotlightBorderEnabledKey = "spotlightBorderEnabled"
    private static let outputFolderBookmarkKey = "outputFolderBookmark"
    private static let saveFormatKey = "saveFormat"
    // Idle auto-close (issue #283) — see `SettingsStore.editorIdleCloseInterval`.
    private static let editorIdleCloseIntervalKey = "editorIdleCloseInterval"
    // Continuous text size (issue #280) — see `SettingsStore.lastUsedTextSize`.
    private static let lastUsedTextSizeKey = "lastUsedTextSize"

    private var defaults = DefaultsSnapshot()

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        defaults.restore()
    }

    /// All four toggles ship ON, and `UserDefaults.bool(forKey:)` answers `false` for an absent
    /// key — so each getter has to special-case "never set". A regression here silently turns a
    /// default-on behaviour off for every user who has not touched Preferences.
    func testTogglesDefaultToOnWhenTheKeyWasNeverSet() {
        defaults.remove(Self.closeEditorAfterCopyKey)
        defaults.remove(Self.closeEditorAfterSaveKey)
        defaults.remove(Self.revealInFinderAfterSaveKey)
        defaults.remove(Self.spotlightBorderEnabledKey)

        XCTAssertTrue(SettingsStore.closeEditorAfterCopy, "closeEditorAfterCopy defaults to ON")
        XCTAssertTrue(SettingsStore.closeEditorAfterSave, "closeEditorAfterSave defaults to ON")
        XCTAssertTrue(SettingsStore.revealInFinderAfterSave, "revealInFinderAfterSave defaults to ON")
        XCTAssertTrue(SettingsStore.spotlightBorderEnabled, "spotlightBorderEnabled defaults to ON")
    }

    /// The setter writes to the persistent domain under the documented key, and the getter reads
    /// back what was written — in both directions, because only checking the `false` write would
    /// pass for a getter that had been broken into always answering `false`.
    func testTogglesPersistUnderTheirDocumentedKeys() {
        defaults.capture(Self.closeEditorAfterCopyKey)
        defaults.capture(Self.closeEditorAfterSaveKey)
        defaults.capture(Self.revealInFinderAfterSaveKey)
        defaults.capture(Self.spotlightBorderEnabledKey)

        for value in [false, true] {
            assertRoundTrip(
                Self.closeEditorAfterCopyKey, value,
                set: { SettingsStore.closeEditorAfterCopy = $0 },
                get: { SettingsStore.closeEditorAfterCopy }
            )
            assertRoundTrip(
                Self.closeEditorAfterSaveKey, value,
                set: { SettingsStore.closeEditorAfterSave = $0 },
                get: { SettingsStore.closeEditorAfterSave }
            )
            assertRoundTrip(
                Self.revealInFinderAfterSaveKey, value,
                set: { SettingsStore.revealInFinderAfterSave = $0 },
                get: { SettingsStore.revealInFinderAfterSave }
            )
            assertRoundTrip(
                Self.spotlightBorderEnabledKey, value,
                set: { SettingsStore.spotlightBorderEnabled = $0 },
                get: { SettingsStore.spotlightBorderEnabled }
            )
        }
    }

    /// Issue #160's whole crux, carried forward through #166's removal of the `~/Downloads`
    /// fallback: a fresh install (no bookmark ever stored) must resolve as `.neverChosen`, not
    /// `.unavailable` — the two used to share a single `nil`/fallback-`URL` result, and callers
    /// (the folder chooser) need to tell "never asked" apart from "asked, then lost" to pick the
    /// right wording. `testOutputFolderOverride` is left untouched (nil, its default) so this
    /// exercises real bookmark resolution rather than the test hook.
    func testResolvedOutputFolderIsNeverChosenWhenNoBookmarkWasEverStored() {
        defaults.remove(Self.outputFolderBookmarkKey)

        guard case .neverChosen = SettingsStore.resolvedOutputFolder else {
            return XCTFail("A fresh install with no stored bookmark should resolve as .neverChosen")
        }
        XCTAssertNil(SettingsStore.outputFolder, "The plain getter must also read as unset")
    }

    /// The setter's failure path (fable-audit): `newValue.bookmarkData(options: .withSecurityScope,
    /// …)` requires the target to actually exist on disk, so a URL built from a fresh UUID under the
    /// temp directory reliably makes it throw — confirmed directly below before relying on it, per
    /// this repo's "double-check every step" discipline, rather than assumed from reading the API.
    /// The setter's `catch` branch only logs; it must not write a partial/stale bookmark, and the
    /// getter must not paper over the failure by handing back the `URL` it was given (there is no
    /// such fallback in the implementation — this asserts the absence stays that way).
    func testSettingOutputFolderToAnUnbookmarkableURLLeavesTheKeyAbsent() {
        defaults.remove(Self.outputFolderBookmarkKey)

        let nonExistent = FileManager.default.temporaryDirectory
            .appendingPathComponent("shotsumo-settings-store-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("does-not-exist", isDirectory: true)

        XCTAssertThrowsError(
            try nonExistent.bookmarkData(
                options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil
            ),
            "A URL with no file on disk must fail to bookmark, or this test isn't exercising the " +
            "failure path it claims to"
        )

        SettingsStore.outputFolder = nonExistent

        XCTAssertNil(
            UserDefaults.standard.object(forKey: Self.outputFolderBookmarkKey),
            "A failed bookmark must not write a stale/partial entry under the documented key"
        )
        XCTAssertNil(SettingsStore.outputFolder, "The getter must not fall back to the URL that failed to persist")
        guard case .neverChosen = SettingsStore.resolvedOutputFolder else {
            return XCTFail("A folder whose bookmark never persisted must resolve the same as never having chosen one")
        }
    }

    /// The other half of the same distinction: a bookmark that exists but fails to resolve (here,
    /// deliberately corrupted data under the documented key) must come back as `.unavailable`, not
    /// `.neverChosen` — this is the "the user picked a folder and it's gone" case, which needs its
    /// own chooser wording (`OutputFolderPicker.Reason.unavailable`) rather than being silently
    /// folded into "never asked."
    func testResolvedOutputFolderIsUnavailableWhenTheStoredBookmarkFailsToResolve() {
        defaults.set(Self.outputFolderBookmarkKey, Data("not a bookmark".utf8))

        guard case .unavailable = SettingsStore.resolvedOutputFolder else {
            return XCTFail("A bookmark that fails to resolve should come back as .unavailable")
        }
        XCTAssertNil(SettingsStore.outputFolder, "The plain getter reads unresolvable the same as unset")
    }

    /// The fallback the first ⌘S leans on when the setter above could not mint a bookmark
    /// (fable-audit): `transientOutputFolder(_:)` hands back the URL it was given, and `withAccess`
    /// on it writes without a security-scoped bracket — the grant the `NSOpenPanel` just made is
    /// what carries the save. Before this existed, a bookmark failure meant re-resolution answered
    /// `.neverChosen` and the save was dropped in complete silence: no file, no HUD, no alert.
    ///
    /// Asserted here rather than through `EditorWindowController` because the production trigger is
    /// an `NSOpenPanel` sheet — it needs a person to pick a folder, so that branch cannot be driven
    /// from a headless `make test`. All the editor adds on top of what this covers is one
    /// `beginExport(.save,…)` call, and `EditorExportTests` already exercises that against a folder
    /// carrying the same `needsSecurityScope: false` (its `testOutputFolderOverride` is built by
    /// this very factory).
    func testTransientOutputFolderWritesWithoutSecurityScopedAccess() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("shotsumo-transient-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let transient = SettingsStore.transientOutputFolder(folder)
        XCTAssertEqual(transient.url, folder, "The factory must hand back the picked URL unchanged")

        // `startAccessingSecurityScopedResource()` answers false for a URL that never came from a
        // bookmark, so what is actually under test is that `withAccess` still runs the body and the
        // write lands — a `withAccess` that gated on that grant would silently produce no file,
        // which is exactly the failure this fallback exists to end.
        let written = try transient.withAccess { url -> URL in
            let target = url.appendingPathComponent("probe.dat")
            try Data("probe".utf8).write(to: target)
            return target
        }
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: written.path),
            "A transient folder must be writable through withAccess with no bookmark behind it"
        )
    }

    /// `SettingsStore.makeFilename` is the naming *policy* the auto-save path depends on: the
    /// uniquifier in `Exporter` assumes a name whose only variable part is a 1-second-resolution
    /// timestamp, and the format is documented as shell/URL-safe (no spaces, no colons).
    ///
    /// The extension is asserted per format (issue #176) rather than as a fixed `.png`, and the
    /// format is passed explicitly so this does not depend on the preference this machine happens
    /// to hold.
    func testMakeFilenameIsTimestampedAndShellSafe() {
        for format in SettingsStore.ImageFormat.allCases {
            // A fixed instant, so this asserts the shape rather than whatever `Date()` happens to be.
            let name = SettingsStore.makeFilename(date: Date(timeIntervalSince1970: 0), format: format)
            XCTAssertTrue(name.hasPrefix("ShotSumo_"), "Filenames are prefixed with the app name: \(name)")
            XCTAssertTrue(
                name.hasSuffix(".\(format.fileExtension)"),
                "\(format) must name its own extension: \(name)"
            )
            XCTAssertFalse(name.contains(" "), "Filenames must be shell-safe: \(name)")
            XCTAssertFalse(name.contains(":"), "A colon is a path separator in Finder: \(name)")
        }
    }

    /// The save format ships as PNG and has to *read* as PNG on a fresh install, where the key has
    /// never been written — a deliberate choice, not a placeholder; see `SettingsStore.saveFormat`
    /// for why (issue #176 introduced the choice of formats, issue #184 briefly made AVIF the
    /// default, issue #344 reverted to PNG now that AVIF/HEIC are a Pro feature). Also covers the
    /// unrecognised-value path: a raw string this build does not know (an older or newer release's
    /// format, or a hand-edited plist) falls back to PNG rather than trapping in `init(rawValue:)`.
    func testSaveFormatDefaultsToPNGForAbsentAndUnknownValues() {
        defaults.remove(Self.saveFormatKey)
        XCTAssertEqual(SettingsStore.saveFormat, .png, "A fresh install must save PNG")

        defaults.set(Self.saveFormatKey, "jxl")
        XCTAssertEqual(SettingsStore.saveFormat, .png, "An unknown stored format must fall back to PNG")
    }

    /// Every case round-trips through the app's real preference domain under the documented key,
    /// stored as its raw string — the same contract the toggles above assert.
    func testSaveFormatRoundTripsThroughTheAppsPreferenceDomain() {
        for format in SettingsStore.ImageFormat.allCases {
            defaults.capture(Self.saveFormatKey)
            SettingsStore.saveFormat = format
            XCTAssertEqual(
                UserDefaults.standard.object(forKey: Self.saveFormatKey) as? String, format.rawValue,
                "\(format) should be stored as its raw value under \(Self.saveFormatKey)"
            )
            XCTAssertEqual(SettingsStore.saveFormat, format, "\(format) should read back unchanged")
        }
    }

    /// A fresh install, and a stored value this build no longer recognises (a case removed since,
    /// or a hand-edited plist), must both read back as `.fifteenMinutes` — the issue's own default —
    /// same contract as `saveFormat`'s AVIF fallback above, but landing on the feature's *default*
    /// interval rather than on `.never`, so a corrupt entry degrades to "the feature still runs".
    func testIdleCloseIntervalDefaultsToFifteenMinutesForAbsentAndUnknownValues() {
        defaults.remove(Self.editorIdleCloseIntervalKey)
        XCTAssertEqual(SettingsStore.editorIdleCloseInterval, .fifteenMinutes, "A fresh install must default to 15 minutes")

        defaults.set(Self.editorIdleCloseIntervalKey, 7)
        XCTAssertEqual(SettingsStore.editorIdleCloseInterval, .fifteenMinutes, "An unrecognised stored value must fall back to 15 minutes")
    }

    /// Every case round-trips through the app's real preference domain under the documented key,
    /// stored as its raw `Int` (minutes) — the same contract `saveFormat` asserts for its own raw
    /// string.
    func testIdleCloseIntervalRoundTripsThroughTheAppsPreferenceDomain() {
        for interval in SettingsStore.EditorIdleCloseInterval.allCases {
            defaults.capture(Self.editorIdleCloseIntervalKey)
            SettingsStore.editorIdleCloseInterval = interval
            XCTAssertEqual(
                UserDefaults.standard.object(forKey: Self.editorIdleCloseIntervalKey) as? Int, interval.rawValue,
                "\(interval) should be stored as \(interval.rawValue) under \(Self.editorIdleCloseIntervalKey)"
            )
            XCTAssertEqual(SettingsStore.editorIdleCloseInterval, interval, "\(interval) should read back unchanged")
        }
    }

    /// `.never` is the one case with no timeout at all — `seconds` must be `nil` for it and a real
    /// interval (in seconds) for every other case, which is the switch `EditorIdleTimeoutPolicy`
    /// turns into "install no timer" versus "install one".
    func testIdleCloseIntervalSecondsIsNilOnlyForNever() {
        XCTAssertNil(SettingsStore.EditorIdleCloseInterval.never.seconds)
        XCTAssertEqual(SettingsStore.EditorIdleCloseInterval.fiveMinutes.seconds, 5 * 60)
        XCTAssertEqual(SettingsStore.EditorIdleCloseInterval.fifteenMinutes.seconds, 15 * 60)
        XCTAssertEqual(SettingsStore.EditorIdleCloseInterval.thirtyMinutes.seconds, 30 * 60)
        XCTAssertEqual(SettingsStore.EditorIdleCloseInterval.sixtyMinutes.seconds, 60 * 60)
    }

    /// `lastUsedTextSize` (issue #280) — the text tool's own continuous size, no longer sharing
    /// `lastUsedSizeIndex` with the stroke ladder (see `EditorStyleMemoryTests` for the toolbar-level
    /// side of that split). A fresh install, and a stored value of the wrong on-disk type, must both
    /// read back as `Theme.TextSize.medium` — the historical fixed default — rather than trapping the
    /// `as? Double` cast.
    func testTextSizeDefaultsToMediumForAbsentAndWrongTypeValues() {
        defaults.remove(Self.lastUsedTextSizeKey)
        XCTAssertEqual(SettingsStore.lastUsedTextSize, Theme.TextSize.medium, "A fresh install must read back as medium")

        defaults.set(Self.lastUsedTextSizeKey, "forty-four")
        XCTAssertEqual(SettingsStore.lastUsedTextSize, Theme.TextSize.medium, "A wrong-type stored value must fall back to medium")
    }

    /// Round-trips at a handful of representative points across the whole clamp range, stored as a
    /// `Double` under the documented key — the same contract the toggles and `saveFormat` above
    /// assert for their own values.
    func testTextSizeRoundTripsThroughTheAppsPreferenceDomain() {
        defaults.capture(Self.lastUsedTextSizeKey)
        for size: CGFloat in [8, 30, 44, 250, 400] {
            SettingsStore.lastUsedTextSize = size
            XCTAssertEqual(
                UserDefaults.standard.object(forKey: Self.lastUsedTextSizeKey) as? Double, Double(size),
                "\(size) should be stored as a Double under \(Self.lastUsedTextSizeKey)"
            )
            XCTAssertEqual(SettingsStore.lastUsedTextSize, size, "\(size) should read back unchanged")
        }
    }

    /// Bounds from issue #280's brief: 8...400 image pixels, enforced on both read and write, at
    /// both ends — a value written by a stale build (or hand-edited via `defaults write`) must never
    /// resolve to a size the canvas can't lay out.
    func testTextSizeClampsToItsRangeOnBothReadAndWrite() {
        defaults.set(Self.lastUsedTextSizeKey, 100_000.0)
        XCTAssertEqual(SettingsStore.lastUsedTextSize, AnnotationStyle.textSizeRange.upperBound)
        defaults.set(Self.lastUsedTextSizeKey, -50.0)
        XCTAssertEqual(SettingsStore.lastUsedTextSize, AnnotationStyle.textSizeRange.lowerBound)

        defaults.capture(Self.lastUsedTextSizeKey)
        SettingsStore.lastUsedTextSize = 100_000
        XCTAssertEqual(
            UserDefaults.standard.object(forKey: Self.lastUsedTextSizeKey) as? Double,
            Double(AnnotationStyle.textSizeRange.upperBound)
        )
        SettingsStore.lastUsedTextSize = -50
        XCTAssertEqual(
            UserDefaults.standard.object(forKey: Self.lastUsedTextSizeKey) as? Double,
            Double(AnnotationStyle.textSizeRange.lowerBound)
        )
    }

    /// Writes `value` through `set`, then checks both the raw stored object and what `get` answers.
    /// Reading `UserDefaults.standard.object(forKey:)` — not `bool(forKey:)` — is what distinguishes
    /// "stored as `false`" from "never stored", the exact distinction the defaults above turn on.
    private func assertRoundTrip(
        _ key: String,
        _ value: Bool,
        set: (Bool) -> Void,
        get: () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        set(value)
        XCTAssertEqual(
            UserDefaults.standard.object(forKey: key) as? Bool, value,
            "\(key) should be stored as \(value) in the app's preference domain",
            file: file, line: line
        )
        XCTAssertEqual(get(), value, "\(key) should read back as \(value)", file: file, line: line)
    }
}
